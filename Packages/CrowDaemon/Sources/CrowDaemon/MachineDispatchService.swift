import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Takes sessions Corveil queued for this machine (crow#1824).
///
/// While `machines.identity` and `machines.dispatch` are on and the operator
/// opted this machine in (`crow machine dispatch enable`), every 15 s it asks
/// each Corveil destination (``DispatchDestination``: a gateway an uploading
/// workspace sends to, asked with the workspace's machine key when it has one,
/// ADR 0057) for claimable `crow-session` runs, reads each one, and
/// runs ``MachineDispatchPolicy`` on it. Each destination is polled by its
/// own task, so one gateway's queue or slow answers never delay another's:
///
/// - **start**: claim it, then start the session through the RPC's guarded
///   mode (`work-on-issue`, `start-review`, `create-manager` with
///   `mcp_origin` naming the run), so it gets the ADR 0019 audit line, URL
///   rules, opt-out and pane check;
/// - **approve**: hold it for the operator's Approve or Decline in the Inbox;
/// - **refuse**: a run pinned to this machine is claimed and completed with
///   the reason; a run routed by workspace is left for another machine;
/// - over the concurrency cap, a run waits for a later poll.
///
/// Once the session exists, its id is written to the ledger and onto the
/// session, then the run is completed with `{session_id, machine_uid,
/// session_name}`. A session that doesn't appear within 15 minutes fails the
/// run. crowd.log gets one `[dispatch]` line per claim, approval, refusal and
/// start. No line holds a key.
///
/// Off, it sends nothing at all: no list, no `whoami`.
actor MachineDispatchService {
    static let pollInterval: TimeInterval = 15
    static let maxBackoff: TimeInterval = 5 * 60
    /// How long a claim holds the run; renewed every ``leaseRenewal``.
    static let leaseSeconds = 300
    static let leaseRenewal: TimeInterval = 60
    /// How long a started run may take to show its session.
    static let sessionTimeout: TimeInterval = 15 * 60
    /// How often a `work-on-issue` start looks for its session.
    static let sessionPoll: TimeInterval = 5
    /// How long a `whoami` answer is trusted.
    static let whoamiTTL: TimeInterval = 60 * 60
    static let unreadableConfigRetry: TimeInterval = 5
    /// How many times one completion is sent before the run's task gives it
    /// back to the poll, and the first wait between tries (doubled, capped
    /// at a minute). The tries fit inside one lease, which the run's task
    /// keeps renewing meanwhile.
    static let completionAttempts = 6
    static let completionRetry: TimeInterval = 5
    /// How often the poll sends a completion Corveil hasn't accepted yet.
    static let completionRepoll: TimeInterval = 5 * 60
    /// The wait before a claim Corveil refused is tried again; it doubles
    /// with each refusal up to ``maxClaimRetry``.
    static let claimRetry: TimeInterval = 5 * 60
    static let maxClaimRetry: TimeInterval = 60 * 60
    /// How many runs a listing asks for at first, and at most. Corveil lists
    /// the oldest first, caps a page at 500 and takes no offset.
    static let listLimit = 25
    static let maxListLimit = 500
    /// Answers that say the gateway itself is busy or down, not that one run
    /// can't be claimed.
    static let gatewayTrouble: Set<Int> = [429, 502, 503, 504]
    /// How long after its claim a completion is still sent. Past it, the
    /// entry is closed here: Corveil failed the run when its lease lapsed.
    static let completionGiveUp: TimeInterval = 24 * 60 * 60

    /// What the service does to the rest of crowd, injected for tests.
    struct Effects: Sendable {
        /// Run one RPC in-process, through the daemon's router.
        var invoke: @Sendable (_ method: String, _ params: [String: JSONValue]) async throws -> [String: JSONValue]
        /// The newest work session on `url` created at or after `since` that
        /// no dispatch run has marked yet, and that opened in `workspace`.
        var findWorkSession: @Sendable (_ url: String, _ since: Date, _ workspace: String) async
            -> (id: UUID, name: String)?
        /// A session's name, or nil when it doesn't exist.
        var sessionName: @Sendable (UUID) async -> String?
        /// The session a run already started, by the run id on it.
        var sessionForRun: @Sendable (String) async -> (id: UUID, name: String)?
        /// Record the run (and who asked) on the session, in memory and on disk.
        var mark: @Sendable (_ sessionID: UUID, _ runID: String, _ requestedBy: String?) async -> Void
        /// A `start-work` on issue `url` (explore or not) that failed at or
        /// after `since` and was handed to no fallback Manager (the issue
        /// already has a worktree here, say): nothing will set the issue up,
        /// so no session will appear. Its step and message, or nil.
        var setupFailure: @Sendable (_ url: String, _ since: Date, _ explore: Bool) async
            -> (step: String, message: String?)? = { _, _, _ in nil }
    }

    /// A run waiting in the Inbox for the operator.
    struct PendingApproval: Sendable, Equatable {
        var run: CrowSessionRun
        var plan: DispatchPlan
        var destinationID: String
        var baseURL: String
        var seenAt: Date
    }

    struct DestinationState: Sendable, Equatable {
        var baseURL: String
        var workspaces: [String]
        var keyKind: DispatchDestination.KeyKind
        var userID: String?
        /// The org the key belongs to (`whoami`'s `org_id`), when Corveil
        /// says.
        var orgID: String?
        var whoamiAt: Date?
        var lastPollAt: Date?
        var lastOKAt: Date?
        var lastError: String?
        var failures = 0
        var nextPollAt: Date?
        /// `feature_disabled` while Corveil answers that a feature is off for that org.
        var paused: String?
        /// How many runs the next listing asks for
        /// (``nextListLimit(listed:asked:)``).
        var listLimit = MachineDispatchService.listLimit
        /// The last listing came back full at ``maxListLimit``: logged once.
        var fullAtMax = false
    }

    let devRoot: String
    private let identity: MachineIdentityStore
    let ledger: DispatchLedger
    private let transport: any MachineHeartbeatTransport
    private let loadConfig: @Sendable (String) -> AppConfig?
    /// The Corveil keys read so far: one gateway's rejected key or unreadable
    /// reference never costs another gateway its key.
    private let keys: GatewayKeys
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let agentKinds: @Sendable () -> [String]
    private let placement: @Sendable (_ devRoot: String, _ config: AppConfig) -> DispatchPlacement
    private let log: @Sendable (String) -> Void
    private let effects: Effects

    private var idleReason: String? = "not started"
    private var destinations: [DispatchDestination] = []
    private var states: [String: DestinationState] = [:]
    private var signature: String?
    /// An opted-in workspace's Corveil key is an `op://` reference whose read
    /// failed: read again every ``MachineHeartbeatService/unresolvedRetry``,
    /// as the heartbeat does.
    private var anyUnresolved = false
    /// The `op://` reads in flight, by reference (``GatewayKeys``), off the
    /// poll path: a pass doesn't wait for them.
    private var keyReads: [String: Task<Void, Never>] = [:]
    /// An opted-in workspace's `op://` reference hasn't been read yet, so a
    /// destination missing now may only be waiting for its key.
    private var anyUnread = false
    private var pending: [String: PendingApproval] = [:]
    /// Runs routed by workspace that a check left in the queue, by id: the
    /// check, its reason, the destination that listed it, what the decision
    /// was made on (``inputs(config:settings:installed:)``) and when. Each
    /// reason is logged once. A check that can pass later (budget,
    /// concurrency) is looked at again on the first poll that finds the
    /// gateway's count below its limit, or the inputs changed; any other when the
    /// config, the opt-in or the installed agents change (the operator fixed
    /// the cause), and every ``leftRecheck`` for what they don't cover (a
    /// clone made since). Dropped when its own destination stops listing it,
    /// never because another destination's listing lacks it.
    private var leftInQueue: [String: LeftInQueue] = [:]
    struct LeftInQueue {
        var check: String
        var reason: String
        var destinationID: String
        var inputs: String
        var at: Date
    }
    /// Workspaces with a Corveil gateway whose `op://` key didn't resolve, by
    /// base URL: which org they are in isn't known until it does.
    private var unreadKeyWorkspaces: [(baseURL: String, name: String)] = []
    /// Claims Corveil refused, by run id: the destination, when the poll may
    /// try again, the wait after that, and Corveil's answer. Such a refusal
    /// usually repeats (Corveil checks a claim against the last heartbeat),
    /// and Corveil audits each one, so the poll tries again at a slower pace
    /// and logs an answer once. Dropped as `leftInQueue` is.
    private var claimRefused: [String: (destinationID: String, retryAt: Date, wait: TimeInterval, text: String)] = [:]
    /// Runs left to another key of the same org, logged once each: run id
    /// to the destination that left it. Dropped as `leftInQueue` is.
    private var notedElsewhere: [String: String] = [:]
    /// Runs the policy passes over for good (pinned to another machine,
    /// tried before, not a queued crow-session run): run id to the
    /// destination that listed it, so the poll doesn't fetch them again.
    /// Dropped as `leftInQueue` is.
    private var passedOver: [String: String] = [:]
    /// Destinations that failed since their poll began
    /// (``failed(_:reply:message:)``). The poll stops there and keeps the
    /// backoff: a gateway that stopped answering costs one timeout a pass,
    /// not one per run it lists, and the gateways after it wait no longer.
    private var failedSincePoll: Set<String> = []
    /// Starts running now, by run id.
    private var running: [String: Task<Void, Never>] = [:]
    /// Each destination's poll in flight, by destination id. A destination
    /// is polled by its own task, which `tick` starts and doesn't wait for:
    /// a gateway with a long queue, or slow answers, delays its own runs
    /// only, never another gateway's. A destination still polling isn't
    /// polled again until it's done.
    private var polling: [String: Task<Void, Never>] = [:]
    /// Destinations whose unfinished runs were picked up again after a
    /// restart. A destination whose key resolves late is picked up then.
    private var resumedDestinations: Set<String> = []
    /// When the poll last sent each completion Corveil hadn't accepted.
    private var completionTriedAt: [String: Date] = [:]

    init(
        devRoot: String,
        identity: MachineIdentityStore = .shared,
        ledger: DispatchLedger = DispatchLedger(),
        transport: any MachineHeartbeatTransport = URLSessionHeartbeatTransport(),
        loadConfig: @escaping @Sendable (String) -> AppConfig? = { ConfigStore.loadConfig(devRoot: $0) },
        resolveSecret: @escaping @Sendable (String) -> String? = { GatewayResolver.opRead($0) },
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
        agentKinds: @escaping @Sendable () -> [String] = {
            AgentRegistry.shared.allKnownAgents().filter(\.available).map(\.agent.kind.rawValue)
        },
        placement: @escaping @Sendable (_ devRoot: String, _ config: AppConfig) -> DispatchPlacement = {
            DispatchPlacement.live(devRoot: $0, config: $1)
        },
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) },
        effects: Effects
    ) {
        self.devRoot = devRoot
        self.identity = identity
        self.ledger = ledger
        self.transport = transport
        self.loadConfig = loadConfig
        self.keys = GatewayKeys(resolve: resolveSecret, now: now)
        self.now = now
        self.sleep = sleep
        self.agentKinds = agentKinds
        self.placement = placement
        self.log = log
        self.effects = effects
    }

    /// Run the loop for the life of crowd.
    nonisolated func start() -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                let wait = await self.tick(waitForPolls: false)
                await self.sleep(wait)
            }
        }
    }

    /// How many destinations are being polled right now. For tests.
    func pollsInFlight() -> Int { polling.count }

    /// Wait for every key read, poll and start in flight to finish. For tests.
    func drain() async {
        while true {
            if let (reference, task) = keyReads.first {
                await task.value
                if keyReads[reference] == task { keyReads[reference] = nil }
            } else if let (id, task) = polling.first {
                await task.value
                if polling[id] == task { polling[id] = nil }
            } else if let (id, task) = running.first {
                await task.value
                running[id] = nil
            } else {
                return
            }
        }
    }

    // MARK: - The poll

    /// Why the poller isn't running, or nil when it is.
    static func idleReason(config: AppConfig, settings: MachineDispatchSettings?) -> String? {
        if !ExperimentFlags.isOn(.machinesDispatch, in: config) { return "machines.dispatch is off" }
        if !ExperimentFlags.isOn(.machinesIdentity, in: config) {
            return "machines.identity is off: Corveil lets only a registered machine claim a run"
        }
        guard let settings, settings.enabled else {
            return "dispatch isn't enabled on this machine (crow machine dispatch enable)"
        }
        return nil
    }

    /// One pass: start the poll of every destination that is due and isn't
    /// still polling, and return the seconds until the next pass. Each poll
    /// runs in its own task. crowd's loop doesn't wait for them
    /// (`waitForPolls: false`); a test that does sees a pass end once every
    /// poll it started has, the starts aside.
    @discardableResult
    func tick(waitForPolls: Bool = true) async -> TimeInterval {
        guard let config = loadConfig(devRoot) else { return Self.unreadableConfigRetry }
        let record = identity.current()
        if let reason = Self.idleReason(config: config, settings: record.dispatch) {
            if idleReason == nil { log("[dispatch] stopped: \(reason)") }
            idleReason = reason
            destinations = []
            states = [:]
            signature = nil
            pending = [:]
            leftInQueue = [:]
            notedElsewhere = [:]
            passedOver = [:]
            claimRefused = [:]
            unreadKeyWorkspaces = []
            anyUnread = false
            return Self.pollInterval
        }
        guard let settings = record.dispatch else { return Self.pollInterval }
        if idleReason != nil {
            log("[dispatch] polling Corveil for sessions sent to this machine: workspaces "
                + "\(settings.workspaces.joined(separator: ",")), kinds "
                + "\(settings.kinds.map(\.rawValue).joined(separator: ","))")
        }
        idleReason = nil
        await refreshDestinations(config, waitForKeys: waitForPolls)
        resumeUnfinished(machineID: record.machineID)
        retryCompletions(machineID: record.machineID)
        closeOrphans()
        let at = now()
        let installed = agentKinds()
        let inputs = Self.inputs(config: config, settings: settings, installed: installed)
        var started: [Task<Void, Never>] = []
        for destination in destinations where polling[destination.id] == nil {
            guard let state = states[destination.id], (state.nextPollAt ?? .distantPast) <= at else { continue }
            let machineID = record.machineID
            let task = Task { [weak self] in
                guard let self else { return }
                await self.poll(destination, machineID: machineID, settings: settings, installed: installed,
                                inputs: inputs)
                await self.pollDone(destination.id)
            }
            polling[destination.id] = task
            started.append(task)
        }
        if waitForPolls {
            for task in started { await task.value }
        }
        // Approvals for a destination that went away go with it.
        let live = Set(destinations.map(\.id))
        pending = pending.filter { live.contains($0.value.destinationID) }
        leftInQueue = leftInQueue.filter { live.contains($0.value.destinationID) }
        notedElsewhere = notedElsewhere.filter { live.contains($0.value) }
        passedOver = passedOver.filter { live.contains($0.value) }
        claimRefused = claimRefused.filter { live.contains($0.value.destinationID) }
        return nextWait()
    }

    /// Build the destinations of `config` from the keys read so far
    /// (``GatewayKeys``), and start reading the `op://` references that need
    /// it: never read, a key a gateway answered 401 to (that gateway's only),
    /// or one whose read failed ``MachineHeartbeatService/unresolvedRetry``
    /// ago (1Password was locked, say), the heartbeat's rule. The reads run
    /// in the background; a later pass picks up what they read. So a key
    /// that can't be read, or a gateway's rejected key, never holds up or
    /// drops another gateway. A test's pass (`waitForKeys`) waits for them.
    private func refreshDestinations(_ config: AppConfig, waitForKeys: Bool = false) async {
        let sig = DispatchDestination.signature(config)
        var resolution = keys.dispatchDestinations(in: config)
        // Each reference in its own task: one that takes its full timeout
        // holds up no other gateway's read.
        for reference in resolution.toRead.sorted() where keyReads[reference] == nil {
            let keys = self.keys
            keyReads[reference] = Task { [weak self] in
                await keys.readOffActor(reference)
                await self?.keyReadDone(reference)
            }
        }
        if waitForKeys, !keyReads.isEmpty {
            for task in Array(keyReads.values) { await task.value }
            resolution = keys.dispatchDestinations(in: config)
        }
        let resolved = resolution.list, unresolved = resolution.unresolved
        if unresolved && !anyUnresolved {
            log("[dispatch] an opted-in workspace's Corveil key (op://) didn't resolve; tried again every "
                + "\(Int(MachineHeartbeatService.unresolvedRetry / 60)) minutes")
        }
        signature = sig
        anyUnresolved = unresolved
        anyUnread = resolution.unread
        destinations = resolved
        let served = Set(resolved.flatMap(\.workspaces))
        unreadKeyWorkspaces = config.workspaces.compactMap { workspace in
            guard workspace.uploadSessionLogs, !served.contains(workspace.name), let gateway = workspace.gateway,
                  DispatchDestination.hasKeyReference(workspace) else { return nil }
            var base = gateway.baseURL.trimmingCharacters(in: .whitespaces)
            if base.hasSuffix("/") { base.removeLast() }
            return (base, workspace.name)
        }
        var next: [String: DestinationState] = [:]
        for d in resolved {
            var state = states[d.id] ?? DestinationState(
                baseURL: d.baseURL, workspaces: d.workspaces, keyKind: d.keyKind)
            state.workspaces = d.workspaces
            next[d.id] = state
        }
        states = next
    }

    private func keyReadDone(_ reference: String) {
        keyReads[reference] = nil
    }

    private func poll(
        _ d: DispatchDestination, machineID: String,
        settings: MachineDispatchSettings, installed: [String], inputs: String
    ) async {
        let at = now()
        states[d.id]?.lastPollAt = at
        failedSincePoll.remove(d.id)
        // A machine key that can't be used: nothing is sent, and no other key
        // is tried in its place.
        if let problem = d.keyProblem {
            failed(d, reply: nil, message: problem)
            return
        }

        // Whose key this is: a run's requester must be that user.
        if states[d.id]?.userID == nil
            || at.timeIntervalSince(states[d.id]?.whoamiAt ?? .distantPast) >= Self.whoamiTTL {
            guard let reply = await send(CorveilDispatchAPI.whoami(baseURL: d.baseURL, apiKey: d.key), d) else {
                return
            }
            guard reply.ok, let user = Self.userID(reply.body) else {
                failed(d, reply: reply)
                return
            }
            let org = Self.orgID(reply.body)
            if let problem = d.orgProblem(whoami: reply.body) {
                failed(d, reply: nil, message: problem)
                return
            }
            states[d.id]?.userID = user
            states[d.id]?.orgID = org
            states[d.id]?.whoamiAt = at
        }

        // The heartbeat's lists, cut to Corveil's limits the same way: Corveil
        // checks a claim against the last heartbeat, so a run listed for a
        // workspace or agent past those limits would be refused at every claim.
        let mine = settings.workspaces.filter(d.workspaces.contains)
        let advertised = Set(MachineHeartbeat.advertised(workspaces: d.workspaces))
            .intersection(MachineHeartbeat.advertised(workspaces: mine))
        let routable = mine.filter(advertised.contains)
        let caps = CorveilDispatchAPI.caps(
            machineID: machineID, workspaces: routable, agents: MachineHeartbeat.advertised(agentKinds: installed))
        let limit = states[d.id]?.listLimit ?? Self.listLimit
        guard let reply = await send(
            CorveilDispatchAPI.listClaimable(baseURL: d.baseURL, apiKey: d.key, caps: caps, limit: limit), d)
        else { return }
        guard reply.ok else {
            failed(d, reply: reply)
            return
        }
        let listed = CrowSessionRun.parseList(reply.body)
            .sorted { ($0.createdAt ?? .distantPast, $0.id) < ($1.createdAt ?? .distantPast, $1.id) }
        noteListed(listed.count, asked: limit, d)
        let listedIDs = Set(listed.map(\.id))
        // A run no longer listed was claimed, expired or withdrawn. A full
        // page can leave out runs still queued: what it lists is all that's
        // known, so the rest are fetched again if they come back.
        pending = pending.filter { $0.value.destinationID != d.id || listedIDs.contains($0.key) }
        leftInQueue = leftInQueue.filter { $0.value.destinationID != d.id || listedIDs.contains($0.key) }
        notedElsewhere = notedElsewhere.filter { $0.value != d.id || listedIDs.contains($0.key) }
        passedOver = passedOver.filter { $0.value != d.id || listedIDs.contains($0.key) }
        claimRefused = claimRefused.filter { $0.value.destinationID != d.id || listedIDs.contains($0.key) }

        for row in listed {
            if ledger.entry(row.id) != nil || running[row.id] != nil || pending[row.id] != nil
                || passedOver[row.id] != nil { continue }
            if let left = leftInQueue[row.id], left.inputs == inputs,
               Self.passesLater(left.check)
                ? stillWaits(left.check, destinationID: d.id, settings: settings)
                : now().timeIntervalSince(left.at) < Self.leftRecheck { continue }
            if let refused = claimRefused[row.id], now() < refused.retryAt { continue }
            // Dispatch turned off, or this destination gone, since the poll
            // began: the rest of its runs aren't read.
            guard pollGoesOn(d.id) else { return }
            guard let fetched = await send(
                CorveilDispatchAPI.getRun(baseURL: d.baseURL, apiKey: d.key, runID: row.id), d) else { return }
            if fetched.status == 404 { continue }
            guard fetched.ok, let run = CrowSessionRun.parseOne(fetched.body), run.id == row.id else {
                failed(d, reply: fetched)
                return
            }
            await consider(run, destination: d, installed: installed)
            // A claim or completion that timed out: the gateway backs off,
            // and the rest of its runs wait for its next poll.
            if failedSincePoll.contains(d.id) { return }
        }
        guard !failedSincePoll.contains(d.id) else { return }
        succeeded(d)
    }

    /// Whether a poll reads its next run: dispatch is still on here and the
    /// destination still configured. `consider` starts nothing otherwise;
    /// this keeps the poll from reading the rest of a long listing for it.
    private func pollGoesOn(_ destinationID: String) -> Bool {
        if let config = loadConfig(devRoot),
           Self.idleReason(config: config, settings: identity.current().dispatch) != nil { return false }
        return destinations.contains { $0.id == destinationID }
    }

    /// The next listing's page size. Corveil lists the oldest runs first, so
    /// a full page can be all runs this machine leaves queued (waiting for
    /// approval in the Inbox, left for another machine), hiding every newer
    /// one: the next listing asks for twice as many. A page that isn't full
    /// listed every run waiting: the next asks for those plus ``listLimit``
    /// new ones. Never more than ``maxListLimit``.
    static func nextListLimit(listed: Int, asked: Int) -> Int {
        if listed >= asked { return min(maxListLimit, asked * 2) }
        return min(maxListLimit, max(listLimit, listed + listLimit))
    }

    private func noteListed(_ count: Int, asked: Int, _ d: DispatchDestination) {
        guard var state = states[d.id] else { return }
        state.listLimit = Self.nextListLimit(listed: count, asked: asked)
        let full = count >= Self.maxListLimit
        if full && !state.fullAtMax {
            log("[dispatch] \(redacted(d.baseURL, d)) lists \(count) runs waiting for this machine, as many as one "
                + "listing holds: a newer run is seen once older ones leave the queue (approve or decline them in "
                + "the Inbox, or cancel them in Corveil)")
        }
        state.fullAtMax = full
        states[d.id] = state
    }

    /// A check a later poll can pass without anyone changing anything.
    static func passesLater(_ check: String) -> Bool {
        check == "hourly-budget" || check == "concurrency"
    }

    /// Whether a run left waiting by `check` would wait again: the gateway's
    /// hourly budget is still spent, or its concurrency cap still reached.
    /// Such a run isn't read again until it could pass, so a queue longer
    /// than the budget costs no request a run on every poll.
    private func stillWaits(_ check: String, destinationID: String, settings: MachineDispatchSettings) -> Bool {
        switch check {
        case "hourly-budget":
            return ledger.budgetCount(since: now().addingTimeInterval(-DispatchLedger.budgetWindow),
                                      destinationID: destinationID) >= settings.perHour
        case "concurrency":
            return inFlightCount(destinationID: destinationID) >= settings.maxConcurrent
        default:
            return false
        }
    }

    /// How often a run left in the queue by any other check is looked at
    /// again while nothing it was decided on changed.
    static let leftRecheck: TimeInterval = 5 * 60

    /// A digest of what a decision is made on that this machine controls:
    /// the config, the opt-in and the installed agents. A run left in the
    /// queue is looked at again once it changes.
    static func inputs(config: AppConfig, settings: MachineDispatchSettings, installed: [String]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var bytes = (try? encoder.encode(config)) ?? Data()
        bytes.append(contentsOf: Array("\n".utf8))
        bytes.append((try? encoder.encode(settings)) ?? Data())
        bytes.append(contentsOf: Array(("\n" + installed.sorted().joined(separator: ",")).utf8))
        return SHA256Digest.hex(Array(bytes))
    }

    private func consider(
        _ run: CrowSessionRun, destination polled: DispatchDestination, installed: [String]
    ) async {
        // Decide from the config, opt-in and destinations as they are now,
        // not as `tick` read them before this poll's waits on Corveil: a
        // workspace moved to another gateway, or dispatch turned off, while
        // the poll waited starts nothing. The next poll decides again.
        guard case .success(let current) = await currentState(polled.id) else { return }
        let d = current.destination, config = current.config, settings = current.settings
        let machineID = current.record.machineID
        let sameOrg = sameOrgWorkspaces(d)
        let context = DispatchPolicyContext(
            machineID: machineID, settings: settings, userID: states[d.id]?.userID,
            destinationWorkspaces: d.workspaces, sameOrgWorkspaces: sameOrg, config: config,
            placement: placement(devRoot, config),
            installedAgents: installed,
            startsLastHour: ledger.budgetCount(
                since: now().addingTimeInterval(-DispatchLedger.budgetWindow), destinationID: d.id))
        switch MachineDispatchPolicy.decide(run, context: context) {
        case .skip:
            guard let workspace = run.workspace, !d.workspaces.contains(workspace), sameOrg.contains(workspace)
            else {
                // Passed over for good: the next poll doesn't fetch it again.
                passedOver[run.id] = d.id
                return
            }
            if notedElsewhere.updateValue(d.id, forKey: run.id) == nil {
                log("[dispatch] run \(run.id) is for workspace \(workspace), which another key on this Corveil "
                    + "serves here (same org, or its org isn't known yet: its whoami hasn't answered or its "
                    + "op:// key isn't read); left for that key's poll")
            }
            return
        case .wait:
            // Neither claimed nor left: the next poll asks `whoami` first,
            // then reads it again.
            return
        case .refuse(let check, let reason):
            if run.isPinned(to: machineID) {
                await claimAndRefuse(run, destination: d, machineID: machineID, check: check, reason: reason)
            } else {
                leaveInQueue(run, destinationID: d.id, check: check, reason: reason,
                             inputs: Self.inputs(config: config, settings: settings, installed: installed))
            }
        case .approve(let plan):
            pending[run.id] = PendingApproval(run: run, plan: plan, destinationID: d.id, baseURL: d.baseURL,
                                              seenAt: now())
            log("[dispatch] run \(run.id) waits for approval in the Inbox: \(Self.describe(plan))"
                + " (source \(run.source ?? "unknown"))")
        case .start(let plan):
            let inFlight = inFlightCount(destinationID: d.id)
            if inFlight >= settings.maxConcurrent {
                leaveInQueue(run, destinationID: d.id, check: "concurrency", reason:
                    "\(inFlight) session(s) dispatched through this gateway are already starting "
                        + "(the limit is \(settings.maxConcurrent) per gateway)",
                    inputs: Self.inputs(config: config, settings: settings, installed: installed))
                return
            }
            leftInQueue[run.id] = nil
            _ = await claimAndStart(run, plan: plan, destination: d, machineID: machineID, approvedBy: nil)
        }
    }

    /// The runs of one destination (one org's gateway) this crowd is still
    /// starting or finishing. The concurrency cap counts these only, so one
    /// org's runs never hold back another org's.
    private func inFlightCount(destinationID: String) -> Int {
        running.keys.filter { ledger.entry($0)?.destinationID == destinationID }.count
    }

    private func leaveInQueue(
        _ run: CrowSessionRun, destinationID: String, check: String, reason: String, inputs: String
    ) {
        let previous = leftInQueue[run.id]
        leftInQueue[run.id] = LeftInQueue(
            check: check, reason: reason, destinationID: destinationID, inputs: inputs, at: now())
        // Once per check, and once per reason for one that doesn't pass on
        // its own (a budget or concurrency count changes with every start).
        guard previous?.check != check || (!Self.passesLater(check) && previous?.reason != reason) else { return }
        let verb = Self.passesLater(check) ? "waits" : "left in the queue for another machine"
        log("[dispatch] run \(run.id) \(verb) (\(check)): \(reason)")
    }

    // MARK: - Claim

    private struct Claim {
        var token: String?
    }

    /// Claim `run`. Nil when Corveil said no (already claimed, not this
    /// machine's, Corveil's dispatch off), logged. A claim that got no
    /// answer, or one that says the gateway itself is busy or down (429,
    /// 502, 503, 504), backs the whole gateway off, as a failed listing
    /// does, and ends its poll.
    private func claim(
        _ run: CrowSessionRun, destination d: DispatchDestination, machineID: String
    ) async -> Claim? {
        guard let reply = await send(CorveilDispatchAPI.claim(
            baseURL: d.baseURL, apiKey: d.key, runID: run.id,
            workerID: CorveilDispatchAPI.workerID(machineID: machineID), leaseSeconds: Self.leaseSeconds), d)
        else { return nil }
        if Self.gatewayTrouble.contains(reply.status) {
            failed(d, reply: reply)
            return nil
        }
        guard reply.ok else {
            let text = redacted(d.errorText(reply), d)
            let previous = claimRefused[run.id]
            let wait = previous.map { min($0.wait * 2, Self.maxClaimRetry) } ?? Self.claimRetry
            claimRefused[run.id] = (d.id, now().addingTimeInterval(wait), wait, text)
            if previous?.text != text {
                log("[dispatch] couldn't claim run \(run.id): \(text); the poll tries again in "
                    + "\(Int(wait / 60)) minutes, then less often")
            }
            if reply.status == 401 { keys.reject(d.key) }
            return nil
        }
        claimRefused[run.id] = nil
        let object = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
        let token = (object?["run_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Claim(token: token)
    }

    private func claimAndRefuse(
        _ run: CrowSessionRun, destination d: DispatchDestination, machineID: String,
        check: String, reason: String
    ) async {
        guard let claimed = await claim(run, destination: d, machineID: machineID) else { return }
        let text = "refused by this machine (\(check)): \(reason)"
        record(run, destinationID: d.id, state: .refused, error: text, finished: true)
        log("[dispatch] refused run \(run.id) (\(check)): \(reason)")
        let outcome = await complete(run.id, destination: d, machineID: machineID, token: claimed.token, error: text)
        if outcome != .accepted { logUncompleted(run.id, outcome) }
        // No answer: the gateway backs off and the poll ends, as for a claim.
        if case .unreachable(let why) = outcome { failed(d, reply: nil, message: why) }
    }

    private func logUncompleted(_ runID: String, _ outcome: CompletionOutcome) {
        let text: String
        switch outcome {
        case .accepted: return
        case .refused(let t), .unreachable(let t): text = t
        }
        log("[dispatch] couldn't complete run \(runID) with Corveil (\(text)); its lease will lapse and fail it")
    }

    /// Claim `run` and start it in the background. Returns the error text when
    /// the claim failed.
    private func claimAndStart(
        _ run: CrowSessionRun, plan: DispatchPlan, destination d: DispatchDestination,
        machineID: String, approvedBy: String?
    ) async -> String? {
        guard let claimed = await claim(run, destination: d, machineID: machineID) else {
            return "Corveil refused the claim: see crowd.log"
        }
        record(run, destinationID: d.id, state: .starting, error: nil, finished: false, approvedBy: approvedBy,
               autonomy: plan.autonomy, runToken: claimed.token)
        log("[dispatch] claimed run \(run.id): \(Self.describe(plan))"
            + (approvedBy.map { ", approved by the \($0)" } ?? ""))
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runStart(run, plan: plan, destination: d, machineID: machineID, token: claimed.token)
        }
        running[run.id] = task
        return nil
    }

    @discardableResult
    private func record(
        _ run: CrowSessionRun, destinationID: String, state: DispatchLedgerEntry.State, error: String?,
        finished: Bool, approvedBy: String? = nil, autonomy: SessionAutonomy? = nil, runToken: String? = nil
    ) -> DispatchLedgerEntry {
        let at = now()
        var entry = DispatchLedgerEntry(
            runID: run.id, state: state, mode: run.mode, workspace: run.workspace,
            url: run.ticketURL ?? run.prURL, requestedBy: run.requestedBy, source: run.source,
            destinationID: destinationID, claimedAt: at, startedAt: nil, finishedAt: finished ? at : nil,
            sessionID: nil, sessionName: nil, error: error, approvedBy: approvedBy,
            autonomy: autonomy?.rawValue)
        entry.runToken = runToken
        save(entry)
        return entry
    }

    /// Write `entry`. A finished run's token is dropped: nothing completes
    /// it again, so the ledger holds a token only while its run is in flight.
    private func save(_ entry: DispatchLedgerEntry) {
        var entry = entry
        if entry.state.finished { entry.runToken = nil }
        do {
            try ledger.upsert(entry, now: now())
        } catch {
            log("[dispatch] couldn't write \(DispatchLedger.fileName) for run \(entry.runID): "
                + error.localizedDescription)
        }
    }

    // MARK: - Start and complete

    /// The params that start `plan` through its RPC's guarded mode.
    static func startParams(_ plan: DispatchPlan, runID: String) -> [String: JSONValue] {
        let caller = MCPCaller.dispatch(runID: UUID(uuidString: runID) ?? UUID())
        var params: [String: JSONValue] = [
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "dispatch_\(plan.mode.rawValue)").json,
        ]
        switch plan.mode {
        case .work where plan.ticketless:
            // `spawn-child` with no parent: a top-level ticketless session in
            // the run's workspace, on a new branch of the repo (crow#1823).
            params["workspace"] = .string(plan.workspace)
            params["repo"] = .string(plan.repo ?? "")
            params["task"] = .string(plan.prompt ?? "")
        case .work, .explore:
            params["url"] = .string(plan.url ?? "")
            params["explore"] = .bool(plan.mode == .explore)
            // The workspace the run was approved for: `start-work` refuses
            // to set the issue up anywhere else.
            params["workspace"] = .string(plan.workspace)
        case .review:
            params["url"] = .string(plan.url ?? "")
        case .manager:
            params["prompt"] = .string(plan.prompt ?? "")
            params["workspace"] = .string(plan.workspace)
            if let agent = plan.agent { params["agent_kind"] = .string(agent) }
        }
        return params
    }

    private func runStart(
        _ run: CrowSessionRun, plan: DispatchPlan, destination d: DispatchDestination,
        machineID: String, token: String?
    ) async {
        let lease = keepLease(run.id, destination: d, machineID: machineID, token: token)
        defer { lease.cancel() }
        var entry = ledger.entry(run.id)
            ?? record(run, destinationID: d.id, state: .starting, error: nil, finished: false,
                      autonomy: plan.autonomy, runToken: token)

        // Delivered again after a session already started for it.
        if let existing = await effects.sessionForRun(run.id) {
            let problem = await applyAutonomy(plan.autonomy, to: existing.id, runID: run.id)
            await finish(&entry, session: existing, destination: d, machineID: machineID, token: token,
                         autonomy: problem)
            return
        }

        let result: [String: JSONValue]
        do {
            result = try await effects.invoke(plan.rpc, Self.startParams(plan, runID: run.id))
        } catch {
            // The RPC's error can name local paths, and another workspace's
            // folder (a clone reached through a worktree): it stays here.
            await fail(&entry, "the session didn't start: \(Self.message(error))",
                       toSender: Self.startFailedForSender(rpc: plan.rpc),
                       destination: d, machineID: machineID, token: token)
            return
        }
        entry.state = .started
        entry.startedAt = now()
        // Saved with the state, so a crowd that restarts before the run is
        // completed still sends it.
        entry.startWarning = Self.startWarning(result)
        save(entry)
        log("[dispatch] started run \(run.id) through \(plan.rpc)")
        if let warning = entry.startWarning { log("[dispatch] run \(run.id): \(warning)") }

        let session: (id: UUID, name: String)?
        if let id = result["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)) {
            let name = await effects.sessionName(id) ?? result["name"]?.stringValue ?? ""
            session = (id, name)
        } else if let url = plan.url {
            switch await waitForWorkSession(
                url: url, workspace: plan.workspace, explore: plan.mode == .explore, since: entry.claimedAt) {
            case .found(let found):
                session = found
            case .setupFailed(let step, let message):
                // The message can name local paths: it stays here.
                await fail(&entry, Self.setupFailed(step: step, message: message),
                           toSender: Self.setupFailedForSender,
                           destination: d, machineID: machineID, token: token)
                return
            case .timedOut:
                session = nil
            }
        } else {
            session = nil
        }
        guard let session else {
            await fail(&entry, "the session didn't appear within \(Int(Self.sessionTimeout / 60)) minutes",
                       destination: d, machineID: machineID, token: token)
            return
        }
        await effects.mark(session.id, run.id, run.requestedBy)
        let problem = await applyAutonomy(plan.autonomy, to: session.id, runID: run.id)
        await finish(&entry, session: session, destination: d, machineID: machineID, token: token,
                     autonomy: problem)
    }

    /// What the sender is told when the start RPC failed. Fixed text: the
    /// RPC's own error stays in this machine's ledger and log.
    static func startFailedForSender(rpc: String) -> String {
        "the session didn't start: \(rpc) failed on that machine; `crow machine dispatch show` there has the reason"
    }

    /// Why a run failed when `start-work` failed and nothing will finish
    /// the setup, kept here: the message can name local paths.
    static func setupFailed(step: String, message: String?) -> String {
        "the session didn't start: start-work failed at \(step)" + (message.map { ": \($0)" } ?? "")
            + ", and no Manager was opened to finish it"
    }

    /// What the sender is told when `start-work` failed and nothing will
    /// finish the setup. Fixed text, as for a failed start.
    static let setupFailedForSender = "the session didn't start: setting the issue up failed on that machine and "
        + "nothing will finish it (the issue may already have a worktree there); `crow machine dispatch show` "
        + "there has the reason"

    /// Why a run's merge setting isn't in force on its session: what the
    /// sender is told (fixed text, as `autonomy_error`), and the reason here
    /// in full, which can name the session's pull request and local state.
    struct AutonomyProblem: Equatable, Sendable {
        let sender: String
        let detail: String
    }

    /// Set the run's autonomy on its session, and read back whether it is
    /// in force. The session exists either way, so the run still completes
    /// with it; a problem (nil when it is in force, or none was asked
    /// for) goes to the sender as `autonomy_error`, so it learns whenever
    /// the setting it asked for isn't in force.
    private func applyAutonomy(
        _ autonomy: SessionAutonomy?, to sessionID: UUID, runID: String
    ) async -> AutonomyProblem? {
        guard let autonomy else { return nil }
        let problem: AutonomyProblem?
        do {
            let result = try await effects.invoke("set-autonomy", [
                "session_id": .string(sessionID.uuidString), "autonomy": .string(autonomy.rawValue),
            ])
            problem = Self.autonomyProblem(result, autonomy: autonomy)
        } catch {
            problem = AutonomyProblem(
                sender: "couldn't set \(autonomy.displayName) on the session; `crow machine dispatch show` on that "
                    + "machine has the reason",
                detail: "couldn't set \(autonomy.displayName) on the session: \(Self.message(error))")
        }
        if let problem { log("[dispatch] run \(runID): \(problem.detail) (session \(sessionID.uuidString))") }
        return problem
    }

    /// What `set-autonomy`'s answer says is wrong with the setting, or nil
    /// when it is in force. Its `warning` with the setting in force is a part
    /// that failed on the session's pull request: `crow:merge` that wouldn't
    /// go on or come off, or a merge that provably won't follow.
    static func autonomyProblem(_ result: [String: JSONValue], autonomy: SessionAutonomy) -> AutonomyProblem? {
        let name = autonomy.displayName
        let warning = result["warning"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let inForce = result["autonomy"]?.stringValue
        guard inForce == autonomy.rawValue else {
            return AutonomyProblem(
                sender: "\(name) isn't in force on the session; `crow machine dispatch show` on that machine has "
                    + "the reason",
                detail: "\(name) isn't in force on the session: " + (warning
                    ?? "set-autonomy answered with \(inForce ?? "nothing") in force"))
        }
        if let warning {
            return AutonomyProblem(
                sender: "\(name) is set, but crowd couldn't bring the session's pull request into line with it; "
                    + "`crow machine dispatch show` on that machine has the reason",
                detail: "\(name) is set, but: \(warning)")
        }
        return nil
    }

    /// The start RPC's warning when it returned a session whose agent isn't
    /// working on the run: `spawn-child` with `agent_started: false`, or
    /// `create-manager` with `seeded: false`. Nil otherwise.
    static func startWarning(_ result: [String: JSONValue]) -> String? {
        let notStarted = result["agent_started"]?.boolValue == false
        let unseeded = result["seeded"]?.boolValue == false
        guard notStarted || unseeded else { return nil }
        if let warning = result["warning"]?.stringValue, !warning.isEmpty { return warning }
        return notStarted ? "the session was created, but its agent didn't start"
            : "the Manager opened without its prompt"
    }

    /// What the sender is told for a ``DispatchLedgerEntry/startWarning``.
    /// Fixed text: the RPC's own warning names local paths and commands, so
    /// it stays in this machine's ledger and log.
    static func senderStartWarning(mode: String?) -> String {
        if mode == MachineDispatchMode.manager.rawValue {
            return "the Manager opened without its prompt, so it isn't working on the request; "
                + "`crow machine dispatch show` on that machine has the reason"
        }
        return "the session was created, but its agent didn't start, so nothing is working on it; "
            + "`crow machine dispatch show` on that machine has the reason and how to start it"
    }

    private enum WorkSessionWait {
        case found((id: UUID, name: String))
        case setupFailed(step: String, message: String?)
        case timedOut
    }

    /// Look for the work session `work-on-issue` sets up in `workspace`,
    /// until ``sessionTimeout`` after the claim. One that opened in another
    /// workspace is never taken, so its id never goes back to the run's org.
    /// Stops early when `start-work` failed and handed the failure to no
    /// Manager: then no session is coming. A failure a Manager took over is
    /// waited out, since the Manager may still set the issue up.
    private func waitForWorkSession(
        url: String, workspace: String, explore: Bool, since: Date
    ) async -> WorkSessionWait {
        let deadline = since.addingTimeInterval(Self.sessionTimeout)
        let from = since.addingTimeInterval(-5)
        while now() < deadline {
            if Task.isCancelled { return .timedOut }
            if let found = await effects.findWorkSession(url, from, workspace) { return .found(found) }
            if let failure = await effects.setupFailure(url, from, explore) {
                return .setupFailed(step: failure.step, message: failure.message)
            }
            await sleep(Self.sessionPoll)
        }
        return .timedOut
    }

    /// The prefix of a started entry's `error` while Corveil hasn't accepted
    /// its completion.
    static let completionPending = "Corveil hasn't accepted the completion yet"

    /// Store the session on the run, then complete it with the session. The
    /// entry is `completed` only once Corveil accepts that: a completion that
    /// can't be delivered is tried again while the lease holds, then by the
    /// poll every ``completionRepoll``, and the entry stays in flight.
    private func finish(
        _ entry: inout DispatchLedgerEntry, session: (id: UUID, name: String),
        destination d: DispatchDestination, machineID: String, token: String?,
        autonomy problem: AutonomyProblem? = nil
    ) async {
        entry.sessionID = session.id.uuidString
        entry.sessionName = session.name
        if entry.startedAt == nil { entry.startedAt = now() }
        entry.state = .started
        if let problem {
            entry.autonomyError = problem.sender
            entry.autonomyDetail = problem.detail
            entry.error = problem.detail
        }
        save(entry)  // before completing: a redelivery or a restart finds it
        var output = ["session_id": session.id.uuidString, "machine_uid": machineID, "session_name": session.name]
        // A failed set-autonomy, or an agent that didn't start, goes to the
        // sender with the session.
        if let autonomyError = entry.autonomyError { output["autonomy_error"] = autonomyError }
        if entry.startWarning != nil { output["start_warning"] = Self.senderStartWarning(mode: entry.mode) }
        let outcome = await deliverCompletion(
            entry.runID, destination: d, machineID: machineID, token: token, output: output, sessionID: session.id)
        running[entry.runID] = nil
        switch outcome {
        case .accepted:
            entry.state = .completed
            entry.finishedAt = now()
            entry.error = entry.autonomyDetail ?? entry.autonomyError
            completionTriedAt[entry.runID] = nil
            save(entry)
            log("[dispatch] run \(entry.runID) completed: session \(session.id.uuidString)")
        case .refused(let text):
            entry.state = .failed
            entry.finishedAt = now()
            entry.error = "Corveil didn't accept the completion (\(text)); session \(session.id.uuidString) keeps "
                + "running here"
            completionTriedAt[entry.runID] = nil
            save(entry)
            log("[dispatch] run \(entry.runID): \(entry.error ?? "")")
        case .unreachable(let text):
            entry.error = "\(Self.completionPending) (\(text)); sent again every "
                + "\(Int(Self.completionRepoll / 60)) minutes"
            completionTriedAt[entry.runID] = now()
            save(entry)
            log("[dispatch] run \(entry.runID): \(entry.error ?? "")")
        }
    }

    /// Fail the run: `reason` is kept here; the sender gets `toSender`,
    /// when the reason holds local detail, or the reason itself.
    private func fail(
        _ entry: inout DispatchLedgerEntry, _ reason: String, toSender: String? = nil,
        destination d: DispatchDestination, machineID: String, token: String?
    ) async {
        entry.state = .failed
        entry.error = reason
        entry.finishedAt = now()
        save(entry)
        log("[dispatch] run \(entry.runID) failed: \(reason)")
        let outcome = await deliverCompletion(
            entry.runID, destination: d, machineID: machineID, token: token, error: toSender ?? reason)
        // Once the completion is sent, as `finish` does: until then the task
        // still owns the run, and `drain` waits for it.
        running[entry.runID] = nil
        switch outcome {
        case .accepted:
            break
        case .unreachable:
            log("[dispatch] couldn't fail run \(entry.runID) with Corveil; its lease will lapse and fail it")
        case .refused(let text):
            log("[dispatch] Corveil didn't accept run \(entry.runID)'s failure (\(text)); its lease will lapse "
                + "and fail it")
        }
    }

    /// What Corveil said to a completion.
    enum CompletionOutcome: Equatable {
        case accepted
        /// A final no (the run was already failed, say): sending it again
        /// won't change it.
        case refused(String)
        /// Not delivered, or a 408, 429 or 5xx: worth sending again.
        case unreachable(String)
    }

    /// Send one completion, up to ``completionAttempts`` times while it is
    /// unreachable. A success that meets a final no after an earlier try
    /// was lost is checked against the run: if Corveil shows it completed
    /// with this session, the earlier try landed.
    private func deliverCompletion(
        _ runID: String, destination d: DispatchDestination, machineID: String, token: String?,
        output: [String: String]? = nil, error: String? = nil, sessionID: UUID? = nil
    ) async -> CompletionOutcome {
        var wait = Self.completionRetry
        var lost = false
        for attempt in 1...Self.completionAttempts {
            let outcome = await complete(
                runID, destination: d, machineID: machineID, token: token, output: output, error: error)
            switch outcome {
            case .accepted:
                return outcome
            case .refused:
                if lost, let sessionID, await completedWith(runID, sessionID: sessionID, destination: d) {
                    return .accepted
                }
                return outcome
            case .unreachable:
                lost = true
                if attempt == Self.completionAttempts { return outcome }
                await sleep(wait)
                wait = min(wait * 2, 60)
            }
        }
        return .unreachable("no attempt was made")
    }

    private func complete(
        _ runID: String, destination d: DispatchDestination, machineID: String, token: String?,
        output: [String: String]? = nil, error: String? = nil
    ) async -> CompletionOutcome {
        let request = CorveilDispatchAPI.complete(
            baseURL: d.baseURL, credential: token ?? d.key, runID: runID,
            workerID: CorveilDispatchAPI.workerID(machineID: machineID), output: output, error: error)
        guard let request else { return .refused("the gateway's base URL is not an http(s) URL") }
        let reply: CorveilReply
        do {
            let (status, body) = try await transport.perform(request)
            reply = CorveilReply(status: status, body: body)
        } catch {
            return .unreachable(redacted(MachineHeartbeatService.describe(error), d))
        }
        if reply.ok { return .accepted }
        // With the claim's run token, a 401 is about the token, not the key.
        let text = redacted(token == nil ? d.errorText(reply) : reply.errorText, d)
        if reply.status == 408 || reply.status == 429 || reply.status >= 500 { return .unreachable(text) }
        return .refused(text)
    }

    /// Whether Corveil shows `runID` completed with `sessionID`.
    private func completedWith(
        _ runID: String, sessionID: UUID, destination d: DispatchDestination
    ) async -> Bool {
        guard let request = CorveilDispatchAPI.getRun(baseURL: d.baseURL, apiKey: d.key, runID: runID),
              let (status, body) = try? await transport.perform(request), (200..<300).contains(status),
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let state = object["status"] as? String, ["completed", "succeeded"].contains(state)
        else { return false }
        let output = object["output"] as? [String: Any]
        return (output?["session_id"] as? String)?.lowercased() == sessionID.uuidString.lowercased()
    }

    /// Send again the completions Corveil hasn't accepted: a started entry
    /// with its session, that no task owns, whose destination is here, once
    /// every ``completionRepoll``. One claimed longer ago than
    /// ``completionGiveUp`` is closed here instead: its lease lapsed long
    /// since, so Corveil has failed it.
    private func retryCompletions(machineID: String) {
        let at = now()
        for var entry in ledger.entries()
        where !entry.state.finished && entry.state == .started && entry.sessionID != nil
            && running[entry.runID] == nil {
            guard let d = destinations.first(where: { $0.id == entry.destinationID }) else { continue }
            if at.timeIntervalSince(entry.claimedAt) >= Self.completionGiveUp {
                entry.state = .failed
                entry.finishedAt = at
                entry.error = "Corveil never accepted the completion; it failed the run when its lease lapsed"
                completionTriedAt[entry.runID] = nil
                save(entry)
                log("[dispatch] run \(entry.runID): \(entry.error ?? "")")
                continue
            }
            guard let tried = completionTriedAt[entry.runID] ?? (entry.error?.hasPrefix(Self.completionPending) == true
                ? .distantPast : nil),
                at.timeIntervalSince(tried) >= Self.completionRepoll else { continue }
            completionTriedAt[entry.runID] = at
            let snapshot = entry
            running[entry.runID] = Task { [weak self] in
                guard let self else { return }
                await self.resume(snapshot, destination: d, machineID: machineID)
            }
        }
    }

    /// Renew the claim's lease every ``leaseRenewal`` of real time until
    /// cancelled. Not on the injected clock: a test's clock that jumps ahead
    /// would spin it.
    private func keepLease(
        _ runID: String, destination d: DispatchDestination, machineID: String, token: String?
    ) -> Task<Void, Never> {
        let transport = self.transport
        return Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.leaseRenewal))
                if Task.isCancelled { return }
                guard let request = CorveilDispatchAPI.heartbeat(
                    baseURL: d.baseURL, credential: token ?? d.key, runID: runID,
                    workerID: CorveilDispatchAPI.workerID(machineID: machineID), leaseSeconds: Self.leaseSeconds)
                else { return }
                _ = try? await transport.perform(request)
            }
        }
    }

    // MARK: - After a restart

    /// Finish what a previous crowd claimed and didn't complete: a session it
    /// already marked completes the run; a work run's session is looked for
    /// until its timeout; anything else fails, since starting it now could
    /// start it twice.
    ///
    /// Runs once per destination, the first pass it is available: one whose
    /// `op://` key resolves late is picked up then, not skipped for good.
    private func resumeUnfinished(machineID: String) {
        let fresh = destinations.filter { !resumedDestinations.contains($0.id) }
        guard !fresh.isEmpty else { return }
        resumedDestinations.formUnion(fresh.map(\.id))
        for entry in ledger.entries() where !entry.state.finished && running[entry.runID] == nil {
            guard let d = fresh.first(where: { $0.id == entry.destinationID }) else { continue }
            if entry.error?.hasPrefix(Self.completionPending) == true { completionTriedAt[entry.runID] = now() }
            let task = Task { [weak self] in
                guard let self else { return }
                await self.resume(entry, destination: d, machineID: machineID)
            }
            running[entry.runID] = task
        }
    }

    /// The error an orphaned entry is closed with.
    static let orphanError = "its Corveil destination isn't available on this machine (it left the config, or its "
        + "op:// key doesn't resolve) and the run's lease has lapsed"

    /// Close unfinished entries nothing will finish: no task owns them, their
    /// destination isn't available (it left the config, or its `op://` key
    /// doesn't resolve, so there is no key to complete them with), and they
    /// were claimed longer ago than the session timeout plus a lease, by
    /// which time Corveil has failed the run when its lease lapsed. Without
    /// this they would stay in flight in `dispatch-get` forever, and a
    /// `starting` one would hold a place in the hourly budget. Nothing is
    /// closed while an `op://` key hasn't had its first read: after a
    /// restart, a destination is missing until its key is read.
    private func closeOrphans() {
        // A key not read yet (crowd just started, say) may be the missing
        // destination's: wait for its first read before calling it gone.
        guard !anyUnread else { return }
        let cutoff = now().addingTimeInterval(-(Self.sessionTimeout + TimeInterval(Self.leaseSeconds)))
        let live = Set(destinations.map(\.id))
        for var entry in ledger.entries()
        where !entry.state.finished && running[entry.runID] == nil && !live.contains(entry.destinationID)
            && entry.claimedAt < cutoff {
            entry.state = .failed
            entry.error = Self.orphanError
            entry.finishedAt = now()
            save(entry)
            log("[dispatch] run \(entry.runID) closed here: \(Self.orphanError), so Corveil has failed it")
        }
    }

    private func resume(
        _ start: DispatchLedgerEntry, destination d: DispatchDestination, machineID: String
    ) async {
        // The claim's token, kept in the ledger: a Corveil that requires it
        // refuses the API key on the heartbeat and the completion.
        let token = start.runToken
        let lease = keepLease(start.runID, destination: d, machineID: machineID, token: token)
        defer { lease.cancel() }
        var entry = start
        if let id = entry.sessionID.flatMap(UUID.init(uuidString:)) {
            let name = await effects.sessionName(id) ?? entry.sessionName ?? ""
            await finish(&entry, session: (id, name), destination: d, machineID: machineID, token: token)
            return
        }
        // Found now, so the previous crowd may have stopped before setting
        // the run's autonomy: set it again (it's idempotent), or tell the
        // sender it isn't in force.
        let autonomy = entry.autonomy.flatMap(SessionAutonomy.init(argument:))
        if let existing = await effects.sessionForRun(entry.runID) {
            let problem = await applyAutonomy(autonomy, to: existing.id, runID: entry.runID)
            await finish(&entry, session: existing, destination: d, machineID: machineID, token: token,
                         autonomy: problem)
            return
        }
        let mode = entry.mode.flatMap(MachineDispatchMode.init(rawValue:))
        if entry.state == .started, mode == .work || mode == .explore, let url = entry.url,
           let canonical = try? MCPSpawnURL.parse(url, expecting: .issue).canonical,
           let workspace = entry.workspace {
            switch await waitForWorkSession(
                url: canonical, workspace: workspace, explore: mode == .explore, since: entry.claimedAt) {
            case .found(let session):
                await effects.mark(session.id, entry.runID, entry.requestedBy)
                let problem = await applyAutonomy(autonomy, to: session.id, runID: entry.runID)
                await finish(&entry, session: session, destination: d, machineID: machineID, token: token,
                             autonomy: problem)
                return
            case .setupFailed(let step, let message):
                await fail(&entry, Self.setupFailed(step: step, message: message),
                           toSender: Self.setupFailedForSender, destination: d, machineID: machineID, token: token)
                return
            case .timedOut:
                break
            }
        }
        await fail(&entry, "crowd restarted before the session was confirmed", destination: d,
                   machineID: machineID, token: token)
    }

    // MARK: - The state a claim is decided on

    /// The config, opt-in and one destination as they are at this moment.
    struct CurrentState {
        let config: AppConfig
        let record: MachineIdentityRecord
        let settings: MachineDispatchSettings
        let destination: DispatchDestination
    }

    enum CurrentStateProblem: Error {
        /// The config can't be read.
        case unreadable
        /// The config changed while the destinations were being rebuilt.
        case changing
        /// Dispatch is off: the opt-in or a flag.
        case off(String)
        /// The destination left the config, or its key changed.
        case gone
    }

    /// What a claim is decided on, read when it is decided. A poll waits on
    /// Corveil (whoami, the listing, a GET per run) after `tick` read the
    /// config, and an Inbox card waits on the operator, so both the poll's
    /// starts and Approve read the config and the opt-in again here. The
    /// destinations are rebuilt from that config first, and the config is
    /// read once more after that wait and must match it, so the decision that
    /// follows (with no wait before its claim) sees which key serves which
    /// workspace now. Dispatch off is checked before anything is resolved.
    func currentState(_ destinationID: String) async -> Result<CurrentState, CurrentStateProblem> {
        func read() -> Result<(AppConfig, MachineIdentityRecord, MachineDispatchSettings), CurrentStateProblem> {
            guard let config = loadConfig(devRoot) else { return .failure(.unreadable) }
            let record = identity.current()
            if let off = Self.idleReason(config: config, settings: record.dispatch) { return .failure(.off(off)) }
            guard let settings = record.dispatch else {
                return .failure(.off("dispatch isn't enabled on this machine (crow machine dispatch enable)"))
            }
            return .success((config, record, settings))
        }
        switch read() {
        case .failure(let problem): return .failure(problem)
        case .success(let (first, _, _)): await refreshDestinations(first)
        }
        switch read() {
        case .failure(let problem):
            return .failure(problem)
        case .success(let (config, record, settings)):
            guard DispatchDestination.signature(config) == signature else { return .failure(.changing) }
            guard let d = destinations.first(where: { $0.id == destinationID }) else { return .failure(.gone) }
            return .success(CurrentState(config: config, record: record, settings: settings, destination: d))
        }
    }

    // MARK: - Approval

    struct ApprovalError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The operator's Approve: claim the run and start it. Budget and
    /// concurrency don't hold an approved run back (the operator chose it),
    /// but it counts toward both.
    ///
    /// Everything is checked against the config as it is now: the card can
    /// outlive a change by a poll. Only a run whose own gateway (the key that
    /// listed it) serves its workspace in the current config starts; any
    /// other answer starts nothing.
    func approve(runID raw: String) async throws -> [String: JSONValue] {
        let runID = raw.lowercased()
        let notWaiting = ApprovalError(message: "no dispatch run \(runID) is waiting for approval on this machine")
        guard let shown = pending[runID] else { throw notWaiting }
        // Fail closed: nothing starts unless dispatch is on right now, not
        // just at the last poll (the card can outlive a disable by a poll),
        // and which workspaces each key serves comes from this config, not
        // the last poll's.
        let current: CurrentState
        switch await currentState(shown.destinationID) {
        case .success(let state):
            current = state
        case .failure(.unreadable):
            throw ApprovalError(message: "this machine's config can't be read right now, so run \(runID) wasn't "
                + "started; try again")
        case .failure(.changing):
            throw ApprovalError(message: "this machine's config changed while run \(runID) was being checked, so "
                + "it wasn't started; try again")
        case .failure(.off(let off)):
            pending[runID] = nil
            throw ApprovalError(message: "run \(runID) wasn't started: \(off)")
        case .failure(.gone):
            pending[runID] = nil
            throw ApprovalError(message: "run \(runID)'s Corveil destination is gone from the config")
        }
        // Read again after the wait: a poll or another Approve may have
        // taken the card meanwhile.
        guard let waiting = pending[runID], waiting.destinationID == shown.destinationID else { throw notWaiting }
        let d = current.destination, config = current.config, settings = current.settings
        let record = current.record
        guard let workspace = waiting.run.workspace, d.workspaces.contains(workspace) else {
            // The next poll decides again: the key that serves the workspace
            // now (in the run's org) puts the card back up, and a run whose
            // workspace is on another org's gateway is refused.
            pending[runID] = nil
            throw ApprovalError(message: "run \(runID) wasn't started: its workspace isn't served by the Corveil "
                + "gateway it was queued on any more")
        }
        // The allowlist may have changed since the card went up. No other
        // key's workspaces count here: this key starts the run or nothing.
        switch MachineDispatchPolicy.decide(waiting.run, context: .init(
            machineID: record.machineID, settings: settings, userID: states[d.id]?.userID,
            destinationWorkspaces: d.workspaces, sameOrgWorkspaces: [], config: config,
            placement: placement(devRoot, config), installedAgents: agentKinds(), startsLastHour: 0)) {
        case .start, .approve:
            break
        case .refuse(let check, let reason):
            throw ApprovalError(message: "run \(runID) no longer passes this machine's checks (\(check)): \(reason)")
        case .wait(let reason):
            // The card stays up: Approve works once the next poll has the
            // key's owner.
            throw ApprovalError(message: "run \(runID) wasn't started yet: \(reason). It's still waiting; approve it "
                + "again after the next poll")
        case .skip:
            pending[runID] = nil
            throw ApprovalError(message: "run \(runID) wasn't started: it isn't this machine's to start any more")
        }
        pending[runID] = nil
        log("[dispatch] operator approved run \(runID)")
        if let error = await claimAndStart(
            waiting.run, plan: waiting.plan, destination: d, machineID: record.machineID, approvedBy: "operator") {
            throw ApprovalError(message: error)
        }
        return ["ok": .bool(true), "run_id": .string(runID), "status": .string("starting")]
    }

    /// The operator's Decline: claim the run and fail it, so it leaves the
    /// queue and the requester sees why.
    func decline(runID raw: String) async throws -> [String: JSONValue] {
        let runID = raw.lowercased()
        guard let waiting = pending[runID] else {
            throw ApprovalError(message: "no dispatch run \(runID) is waiting for approval on this machine")
        }
        guard let d = destinations.first(where: { $0.id == waiting.destinationID }) else {
            pending[runID] = nil
            throw ApprovalError(message: "run \(runID)'s Corveil destination is gone from the config")
        }
        let machineID = identity.current().machineID
        pending[runID] = nil
        guard let claimed = await claim(waiting.run, destination: d, machineID: machineID) else {
            throw ApprovalError(message: "Corveil refused the claim: see crowd.log")
        }
        let text = "declined by the operator"
        record(waiting.run, destinationID: d.id, state: .declined, error: text, finished: true)
        log("[dispatch] operator declined run \(runID)")
        let outcome = await complete(runID, destination: d, machineID: machineID, token: claimed.token, error: text)
        if outcome != .accepted { logUncompleted(runID, outcome) }
        return ["ok": .bool(true), "run_id": .string(runID), "status": .string("declined")]
    }

    // MARK: - Status

    /// `machine-dispatch-get`'s view of the poller.
    func status() -> [String: JSONValue] {
        var body: [String: JSONValue] = [
            "active": .bool(idleReason == nil),
            "idle_reason": idleReason.map(JSONValue.string) ?? .null,
            "unresolved_keys": .bool(idleReason == nil && anyUnresolved),
            "not_polling": notPollingReason().map(JSONValue.string) ?? .null,
        ]
        body["destinations"] = .array(states.values.sorted { $0.baseURL < $1.baseURL }.map { s in
            .object([
                "base_url": .string(s.baseURL),
                "workspaces": .array(s.workspaces.map(JSONValue.string)),
                // Which key its calls carry, never the key (ADR 0057).
                "credential": .string(s.keyKind.rawValue),
                "last_poll_at": Self.iso(s.lastPollAt),
                "last_ok_at": Self.iso(s.lastOKAt),
                "next_poll_at": Self.iso(s.nextPollAt),
                "last_error": s.lastError.map(JSONValue.string) ?? .null,
                "paused": s.paused.map(JSONValue.string) ?? .null,
            ])
        })
        body["pending_approvals"] = .array(pending.values.sorted { $0.seenAt < $1.seenAt }.map(Self.approvalJSON))
        let entries = ledger.entries()
        body["in_flight"] = .array(entries.filter { !$0.state.finished }.map(Self.entryJSON))
        body["recent"] = .array(entries.suffix(20).reversed().map(Self.entryJSON))
        return body
    }

    /// Why an active poller asks no destination at all, or nil.
    private func notPollingReason() -> String? {
        guard idleReason == nil, destinations.isEmpty else { return nil }
        if anyUnresolved {
            return "an opted-in workspace's Corveil key is an op:// reference that didn't resolve; "
                + "tried again every \(Int(MachineHeartbeatService.unresolvedRetry / 60)) minutes"
        }
        if signature == nil { return "not polled yet" }
        return "no workspace uploads session logs to a Corveil gateway, so there is no Corveil key to poll with"
    }

    static func approvalJSON(_ p: PendingApproval) -> JSONValue {
        let marker = MCPRemoteMarker.prefix(for: .dispatch(runID: UUID(uuidString: p.run.id) ?? UUID()))
        return .object([
            "run_id": .string(p.run.id),
            "requested_by": p.run.requestedBy.map(JSONValue.string) ?? .null,
            "source": p.run.source.map(JSONValue.string) ?? .null,
            "base_url": .string(p.baseURL),
            "workspace": .string(p.plan.workspace),
            "mode": .string(p.plan.mode.rawValue),
            "url": p.plan.url.map(JSONValue.string) ?? .null,
            "repo": p.run.repo.map(JSONValue.string) ?? .null,
            "agent": p.plan.agent.map(JSONValue.string) ?? (p.run.agent.map(JSONValue.string) ?? .null),
            "autonomy": p.plan.autonomy.map { .string($0.rawValue) } ?? .null,
            // The prompt is someone else's text: shown behind the marker the
            // session would get, never as Crow's own words.
            "prompt": p.plan.prompt.map { .string(marker + $0) } ?? .null,
            "created_at": iso(p.run.createdAt),
            "expires_at": iso(p.run.expiresAt),
            "seen_at": iso(p.seenAt),
        ])
    }

    static func entryJSON(_ e: DispatchLedgerEntry) -> JSONValue {
        .object([
            "run_id": .string(e.runID),
            "state": .string(e.state.rawValue),
            "mode": e.mode.map(JSONValue.string) ?? .null,
            "workspace": e.workspace.map(JSONValue.string) ?? .null,
            "url": e.url.map(JSONValue.string) ?? .null,
            "requested_by": e.requestedBy.map(JSONValue.string) ?? .null,
            "source": e.source.map(JSONValue.string) ?? .null,
            "claimed_at": iso(e.claimedAt),
            "started_at": iso(e.startedAt),
            "finished_at": iso(e.finishedAt),
            "session_id": e.sessionID.map(JSONValue.string) ?? .null,
            "session_name": e.sessionName.map(JSONValue.string) ?? .null,
            "error": e.error.map(JSONValue.string) ?? .null,
            "approved_by": e.approvedBy.map(JSONValue.string) ?? .null,
            "autonomy_error": e.autonomyError.map(JSONValue.string) ?? .null,
            "autonomy_detail": e.autonomyDetail.map(JSONValue.string) ?? .null,
            "autonomy": e.autonomy.map(JSONValue.string) ?? .null,
            "start_warning": e.startWarning.map(JSONValue.string) ?? .null,
        ])
    }

    static func iso(_ date: Date?) -> JSONValue {
        guard let date else { return .null }
        return .string(ISO8601DateFormatter().string(from: date))
    }

    // MARK: - HTTP

    /// Send `request`. Nil (logged, backed off) when it couldn't be built or
    /// sent.
    private func send(_ request: URLRequest?, _ d: DispatchDestination) async -> CorveilReply? {
        guard let request else {
            failed(d, reply: nil, message: "the gateway's base URL is not an http(s) URL")
            return nil
        }
        do {
            let (status, body) = try await transport.perform(request)
            return CorveilReply(status: status, body: body)
        } catch {
            failed(d, reply: nil, message: MachineHeartbeatService.describe(error))
            return nil
        }
    }

    private func succeeded(_ d: DispatchDestination) {
        guard var state = states[d.id] else { return }
        let at = now()
        if state.failures > 0 || state.paused != nil {
            log("[dispatch] \(redacted(d.baseURL, d)) answering again")
        }
        state.failures = 0
        state.paused = nil
        state.lastError = nil
        state.lastOKAt = at
        state.nextPollAt = at.addingTimeInterval(Self.pollInterval)
        states[d.id] = state
    }

    private func failed(_ d: DispatchDestination, reply: CorveilReply?, message: String? = nil) {
        failedSincePoll.insert(d.id)
        guard var state = states[d.id] else { return }
        let at = now()
        let text = redacted(reply.map(d.errorText) ?? message ?? "failed", d)
        state.lastError = text
        if reply?.featureDisabled == true {
            if state.paused == nil {
                // Reading runs is behind no switch Crow knows the name of.
                log("[dispatch] \(CorveilFeature.offText(nil)): \(redacted(d.baseURL, d)) (\(text)); checked again hourly")
            }
            state.paused = "feature_disabled"
            state.nextPollAt = at.addingTimeInterval(MachineHeartbeat.pausedRetry)
        } else {
            if reply?.status == 401 {
                // This gateway's key only: no other gateway's is read again.
                keys.reject(d.key)
                state.userID = nil
            }
            state.failures += 1
            let wait = min(Self.maxBackoff, Self.pollInterval * pow(2, Double(min(state.failures, 10))))
            state.nextPollAt = at.addingTimeInterval(wait)
            if state.failures == 1 || state.failures % 10 == 0 {
                log("[dispatch] polling \(redacted(d.baseURL, d)) failed (\(text)); "
                    + "\(state.failures) in a row, next try in \(Int(wait)) s")
            }
        }
        states[d.id] = state
    }

    /// The seconds until the next destination is due. One still polling
    /// isn't due: its poll sets its next time when it ends.
    private func nextWait() -> TimeInterval {
        let at = now()
        guard let soonest = states.filter({ polling[$0.key] == nil }).values.compactMap(\.nextPollAt).min() else {
            return Self.pollInterval
        }
        return min(Self.pollInterval, max(1, soonest.timeIntervalSince(at)))
    }

    private func pollDone(_ destinationID: String) {
        polling[destinationID] = nil
    }

    private func redacted(_ text: String, _ d: DispatchDestination) -> String {
        MachineHeartbeat.redacting(text, destinations.map(\.key) + [d.key])
    }

    static func userID(_ body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let id = object["user_id"] as? String, !id.isEmpty else { return nil }
        return id
    }

    static func orgID(_ body: Data) -> String? { whoamiText("org_id", body) }

    static func orgName(_ body: Data) -> String? { whoamiText("org_name", body) }

    private static func whoamiText(_ field: String, _ body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let text = object[field] as? String, !text.isEmpty else { return nil }
        return text
    }

    /// The workspaces this machine's other destinations serve for the same
    /// org as `d`: on the same Corveil (base URL), with the same `org_id`
    /// by `whoami`, or one not known yet (that destination's `whoami` hasn't
    /// answered, or a workspace's `op://` key on that Corveil hasn't been
    /// read; deciding then would fail a run that key can start). Two
    /// workspaces of one org can each carry their own key; Corveil lists a
    /// run under every key of the requester's org, so the run is left to the
    /// destination that serves its workspace. Another org's never count: a
    /// run naming one of those is refused. A destination whose `whoami`
    /// never answers (or a Corveil that sends no `org_id`) leaves such a run
    /// queued, never started: only the destination serving a run's
    /// workspace starts it.
    func sameOrgWorkspaces(_ d: DispatchDestination) -> [String] {
        let org = states[d.id]?.orgID
        let resolved = destinations.filter { other in
            guard other.id != d.id, other.baseURL == d.baseURL else { return false }
            let otherOrg = states[other.id]?.orgID
            return org == nil || otherOrg == nil || org == otherOrg
        }.flatMap(\.workspaces)
        // A key not read yet (1Password locked, say) is an org not known yet.
        let unread = unreadKeyWorkspaces.filter { $0.baseURL == d.baseURL }.map(\.name)
        return resolved + unread.filter { !d.workspaces.contains($0) }
    }

    static func describe(_ plan: DispatchPlan) -> String {
        var text = "\(plan.mode.rawValue) in workspace \(plan.workspace)"
        if let url = plan.url { text += " (\(url))" }
        if let repo = plan.repo { text += " (ticketless, on \(repo))" }
        if let agent = plan.agent { text += " with \(agent)" }
        return text
    }

    static func message(_ error: Error) -> String {
        if let rpc = error as? DispatchRPCFailure { return rpc.message }
        return (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}

/// An RPC error the in-process router answered, as its message.
struct DispatchRPCFailure: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
