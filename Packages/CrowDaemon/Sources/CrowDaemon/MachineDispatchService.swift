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
/// each Corveil destination (the heartbeat's: a gateway an uploading
/// workspace sends to) for claimable `crow-session` runs, reads each one, and
/// runs ``MachineDispatchPolicy`` on it:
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
        var userID: String?
        var whoamiAt: Date?
        var lastPollAt: Date?
        var lastOKAt: Date?
        var lastError: String?
        var failures = 0
        var nextPollAt: Date?
        /// `feature_disabled` while Corveil's dispatch is off for that org.
        var paused: String?
    }

    let devRoot: String
    private let identity: MachineIdentityStore
    let ledger: DispatchLedger
    private let transport: any MachineHeartbeatTransport
    private let loadConfig: @Sendable (String) -> AppConfig?
    private let resolveSecret: @Sendable (String) -> String?
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let agentKinds: @Sendable () -> [String]
    private let log: @Sendable (String) -> Void
    private let effects: Effects

    private var idleReason: String? = "not started"
    private var destinations: [MachineHeartbeatService.Destination] = []
    private var states: [String: DestinationState] = [:]
    private var signature: String?
    private var rereadKeys = false
    private var pending: [String: PendingApproval] = [:]
    /// Runs routed by workspace that a check left in the queue, by id, with
    /// the check: each is logged once, and looked at again only while the
    /// check is one that can pass later (budget, concurrency).
    private var leftInQueue: [String: String] = [:]
    /// Starts running now, by run id.
    private var running: [String: Task<Void, Never>] = [:]
    private var resumed = false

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
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) },
        effects: Effects
    ) {
        self.devRoot = devRoot
        self.identity = identity
        self.ledger = ledger
        self.transport = transport
        self.loadConfig = loadConfig
        self.resolveSecret = resolveSecret
        self.now = now
        self.sleep = sleep
        self.agentKinds = agentKinds
        self.log = log
        self.effects = effects
    }

    /// Run the loop for the life of crowd.
    nonisolated func start() -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                let wait = await self.tick()
                await self.sleep(wait)
            }
        }
    }

    /// Wait for every start in flight to finish. For tests.
    func drain() async {
        while let first = running.first {
            await first.value.value
            running[first.key] = nil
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

    /// One pass: poll every destination that is due, and return the seconds
    /// until the next pass.
    @discardableResult
    func tick() async -> TimeInterval {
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
            return Self.pollInterval
        }
        guard let settings = record.dispatch else { return Self.pollInterval }
        if idleReason != nil {
            log("[dispatch] polling Corveil for sessions sent to this machine: workspaces "
                + "\(settings.workspaces.joined(separator: ",")), kinds "
                + "\(settings.kinds.map(\.rawValue).joined(separator: ","))")
        }
        idleReason = nil
        await refreshDestinations(config)
        if !resumed {
            resumed = true
            resumeUnfinished(machineID: record.machineID)
        }
        closeOrphans()
        let at = now()
        for destination in destinations {
            guard let state = states[destination.id], (state.nextPollAt ?? .distantPast) <= at else { continue }
            await poll(destination, config: config, machineID: record.machineID, settings: settings)
        }
        // Approvals for a destination that went away go with it.
        let live = Set(destinations.map(\.id))
        pending = pending.filter { live.contains($0.value.destinationID) }
        return nextWait()
    }

    private func refreshDestinations(_ config: AppConfig) async {
        let sig = MachineHeartbeatService.signature(config)
        guard sig != signature || rereadKeys else { return }
        rereadKeys = false
        let resolveSecret = self.resolveSecret
        let (resolved, _) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(
                    returning: MachineHeartbeatService.destinations(in: config, resolveSecret: resolveSecret))
            }
        }
        signature = sig
        destinations = resolved
        var next: [String: DestinationState] = [:]
        for d in resolved {
            var state = states[d.id] ?? DestinationState(baseURL: d.baseURL, workspaces: d.workspaces)
            state.workspaces = d.workspaces
            next[d.id] = state
        }
        states = next
    }

    private func poll(
        _ d: MachineHeartbeatService.Destination, config: AppConfig, machineID: String,
        settings: MachineDispatchSettings
    ) async {
        let at = now()
        states[d.id]?.lastPollAt = at

        // Whose key this is: a run's requester must be that user.
        if states[d.id]?.userID == nil
            || at.timeIntervalSince(states[d.id]?.whoamiAt ?? .distantPast) >= Self.whoamiTTL {
            guard let reply = await send(CorveilDispatchAPI.whoami(baseURL: d.baseURL, apiKey: d.apiKey), d) else {
                return
            }
            guard reply.ok, let user = Self.userID(reply.body) else {
                failed(d, reply: reply)
                return
            }
            states[d.id]?.userID = user
            states[d.id]?.whoamiAt = at
        }

        let installed = agentKinds()
        let routable = settings.workspaces.filter(d.workspaces.contains)
        let caps = CorveilDispatchAPI.caps(machineID: machineID, workspaces: routable, agents: installed)
        guard let reply = await send(
            CorveilDispatchAPI.listClaimable(baseURL: d.baseURL, apiKey: d.apiKey, caps: caps), d) else { return }
        guard reply.ok else {
            failed(d, reply: reply)
            return
        }
        let listed = CrowSessionRun.parseList(reply.body)
            .sorted { ($0.createdAt ?? .distantPast, $0.id) < ($1.createdAt ?? .distantPast, $1.id) }
        let listedIDs = Set(listed.map(\.id))
        // A run no longer listed was claimed, expired or withdrawn.
        pending = pending.filter { $0.value.destinationID != d.id || listedIDs.contains($0.key) }
        leftInQueue = leftInQueue.filter { listedIDs.contains($0.key) }

        for row in listed {
            if ledger.entry(row.id) != nil || running[row.id] != nil || pending[row.id] != nil { continue }
            if let check = leftInQueue[row.id], !Self.passesLater(check) { continue }
            guard let fetched = await send(
                CorveilDispatchAPI.getRun(baseURL: d.baseURL, apiKey: d.apiKey, runID: row.id), d) else { return }
            if fetched.status == 404 { continue }
            guard fetched.ok, let run = CrowSessionRun.parseOne(fetched.body), run.id == row.id else {
                failed(d, reply: fetched)
                return
            }
            await consider(run, destination: d, config: config, machineID: machineID, settings: settings,
                           installed: installed)
        }
        succeeded(d)
    }

    /// A check a later poll can pass without anyone changing anything.
    static func passesLater(_ check: String) -> Bool {
        check == "hourly-budget" || check == "concurrency"
    }

    private func consider(
        _ run: CrowSessionRun, destination d: MachineHeartbeatService.Destination, config: AppConfig,
        machineID: String, settings: MachineDispatchSettings, installed: [String]
    ) async {
        let context = DispatchPolicyContext(
            machineID: machineID, settings: settings, userID: states[d.id]?.userID,
            destinationWorkspaces: d.workspaces, config: config,
            installedAgents: installed, startsLastHour: ledger.budgetCount(since: now().addingTimeInterval(-3600)))
        switch MachineDispatchPolicy.decide(run, context: context) {
        case .skip:
            return
        case .refuse(let check, let reason):
            if run.isPinned(to: machineID) {
                await claimAndRefuse(run, destination: d, machineID: machineID, check: check, reason: reason)
            } else {
                leaveInQueue(run, check: check, reason: reason)
            }
        case .approve(let plan):
            pending[run.id] = PendingApproval(run: run, plan: plan, destinationID: d.id, baseURL: d.baseURL,
                                              seenAt: now())
            log("[dispatch] run \(run.id) waits for approval in the Inbox: \(Self.describe(plan))"
                + " (source \(run.source ?? "unknown"))")
        case .start(let plan):
            let inFlight = running.count
            if inFlight >= settings.maxConcurrent {
                leaveInQueue(run, check: "concurrency", reason:
                    "\(inFlight) dispatched session(s) are already starting (the limit is \(settings.maxConcurrent))")
                return
            }
            leftInQueue[run.id] = nil
            _ = await claimAndStart(run, plan: plan, destination: d, machineID: machineID, approvedBy: nil)
        }
    }

    private func leaveInQueue(_ run: CrowSessionRun, check: String, reason: String) {
        guard leftInQueue[run.id] != check else { return }
        leftInQueue[run.id] = check
        let verb = Self.passesLater(check) ? "waits" : "left in the queue for another machine"
        log("[dispatch] run \(run.id) \(verb) (\(check)): \(reason)")
    }

    // MARK: - Claim

    private struct Claim {
        var token: String?
    }

    /// Claim `run`. Nil when Corveil said no (already claimed, not this
    /// machine's, Corveil's dispatch off), logged.
    private func claim(
        _ run: CrowSessionRun, destination d: MachineHeartbeatService.Destination, machineID: String
    ) async -> Claim? {
        guard let reply = await send(CorveilDispatchAPI.claim(
            baseURL: d.baseURL, apiKey: d.apiKey, runID: run.id,
            workerID: CorveilDispatchAPI.workerID(machineID: machineID), leaseSeconds: Self.leaseSeconds), d)
        else { return nil }
        guard reply.ok else {
            log("[dispatch] couldn't claim run \(run.id): \(redacted(reply.errorText, d))")
            if reply.status == 401 { rereadKeys = true }
            return nil
        }
        let object = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
        let token = (object?["run_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Claim(token: token)
    }

    private func claimAndRefuse(
        _ run: CrowSessionRun, destination d: MachineHeartbeatService.Destination, machineID: String,
        check: String, reason: String
    ) async {
        guard let claimed = await claim(run, destination: d, machineID: machineID) else { return }
        let text = "refused by this machine (\(check)): \(reason)"
        record(run, destinationID: d.id, state: .refused, error: text, finished: true)
        log("[dispatch] refused run \(run.id) (\(check)): \(reason)")
        await complete(run.id, destination: d, machineID: machineID, token: claimed.token, error: text)
    }

    /// Claim `run` and start it in the background. Returns the error text when
    /// the claim failed.
    private func claimAndStart(
        _ run: CrowSessionRun, plan: DispatchPlan, destination d: MachineHeartbeatService.Destination,
        machineID: String, approvedBy: String?
    ) async -> String? {
        guard let claimed = await claim(run, destination: d, machineID: machineID) else {
            return "Corveil refused the claim: see crowd.log"
        }
        var entry = record(run, destinationID: d.id, state: .starting, error: nil, finished: false)
        if let approvedBy {
            entry.approvedBy = approvedBy
            try? ledger.upsert(entry)
        }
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
        finished: Bool
    ) -> DispatchLedgerEntry {
        let at = now()
        let entry = DispatchLedgerEntry(
            runID: run.id, state: state, mode: run.mode, workspace: run.workspace,
            url: run.ticketURL ?? run.prURL, requestedBy: run.requestedBy, source: run.source,
            destinationID: destinationID, claimedAt: at, startedAt: nil, finishedAt: finished ? at : nil,
            sessionID: nil, sessionName: nil, error: error, approvedBy: nil)
        save(entry)
        return entry
    }

    private func save(_ entry: DispatchLedgerEntry) {
        do {
            try ledger.upsert(entry)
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
        case .work, .explore:
            params["url"] = .string(plan.url ?? "")
            params["explore"] = .bool(plan.mode == .explore)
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
        _ run: CrowSessionRun, plan: DispatchPlan, destination d: MachineHeartbeatService.Destination,
        machineID: String, token: String?
    ) async {
        let lease = keepLease(run.id, destination: d, machineID: machineID, token: token)
        defer { lease.cancel() }
        var entry = ledger.entry(run.id) ?? record(run, destinationID: d.id, state: .starting, error: nil, finished: false)

        // Delivered again after a session already started for it.
        if let existing = await effects.sessionForRun(run.id) {
            await finish(&entry, session: existing, destination: d, machineID: machineID, token: token)
            return
        }

        let result: [String: JSONValue]
        do {
            result = try await effects.invoke(plan.rpc, Self.startParams(plan, runID: run.id))
        } catch {
            let message = Self.message(error)
            await fail(&entry, "the session didn't start: \(message)", destination: d, machineID: machineID,
                       token: token)
            return
        }
        entry.state = .started
        entry.startedAt = now()
        save(entry)
        log("[dispatch] started run \(run.id) through \(plan.rpc)")

        let session: (id: UUID, name: String)?
        if let id = result["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)) {
            let name = await effects.sessionName(id) ?? result["name"]?.stringValue ?? ""
            session = (id, name)
        } else if let url = plan.url {
            session = await waitForWorkSession(url: url, workspace: plan.workspace, since: entry.claimedAt)
        } else {
            session = nil
        }
        guard let session else {
            await fail(&entry, "the session didn't appear within \(Int(Self.sessionTimeout / 60)) minutes",
                       destination: d, machineID: machineID, token: token)
            return
        }
        await effects.mark(session.id, run.id, run.requestedBy)
        if let autonomy = plan.autonomy {
            do {
                _ = try await effects.invoke("set-autonomy", [
                    "session_id": .string(session.id.uuidString), "autonomy": .string(autonomy.rawValue),
                ])
            } catch {
                log("[dispatch] run \(run.id): couldn't set \(autonomy.displayName) on session "
                    + "\(session.id.uuidString): \(Self.message(error))")
            }
        }
        await finish(&entry, session: session, destination: d, machineID: machineID, token: token)
    }

    /// Look for the work session `work-on-issue` sets up in `workspace`,
    /// until ``sessionTimeout`` after the claim. One that opened in another
    /// workspace is never taken, so its id never goes back to the run's org.
    private func waitForWorkSession(
        url: String, workspace: String, since: Date
    ) async -> (id: UUID, name: String)? {
        let deadline = since.addingTimeInterval(Self.sessionTimeout)
        while now() < deadline {
            if Task.isCancelled { return nil }
            if let found = await effects.findWorkSession(url, since.addingTimeInterval(-5), workspace) {
                return found
            }
            await sleep(Self.sessionPoll)
        }
        return nil
    }

    /// Store the session on the run, then complete it with the session.
    private func finish(
        _ entry: inout DispatchLedgerEntry, session: (id: UUID, name: String),
        destination d: MachineHeartbeatService.Destination, machineID: String, token: String?
    ) async {
        entry.sessionID = session.id.uuidString
        entry.sessionName = session.name
        if entry.startedAt == nil { entry.startedAt = now() }
        entry.state = .started
        save(entry)  // before completing: a redelivery finds it
        await complete(entry.runID, destination: d, machineID: machineID, token: token, output: [
            "session_id": session.id.uuidString, "machine_uid": machineID, "session_name": session.name,
        ])
        entry.state = .completed
        entry.finishedAt = now()
        save(entry)
        running[entry.runID] = nil
        log("[dispatch] run \(entry.runID) completed: session \(session.id.uuidString)")
    }

    private func fail(
        _ entry: inout DispatchLedgerEntry, _ reason: String, destination d: MachineHeartbeatService.Destination,
        machineID: String, token: String?
    ) async {
        entry.state = .failed
        entry.error = reason
        entry.finishedAt = now()
        save(entry)
        running[entry.runID] = nil
        log("[dispatch] run \(entry.runID) failed: \(reason)")
        await complete(entry.runID, destination: d, machineID: machineID, token: token, error: reason)
    }

    private func complete(
        _ runID: String, destination d: MachineHeartbeatService.Destination, machineID: String, token: String?,
        output: [String: String]? = nil, error: String? = nil
    ) async {
        let request = CorveilDispatchAPI.complete(
            baseURL: d.baseURL, credential: token ?? d.apiKey, runID: runID,
            workerID: CorveilDispatchAPI.workerID(machineID: machineID), output: output, error: error)
        guard let reply = await send(request, d), reply.ok else {
            log("[dispatch] couldn't complete run \(runID) with Corveil; its lease will lapse and fail it")
            return
        }
    }

    /// Renew the claim's lease every ``leaseRenewal`` of real time until
    /// cancelled. Not on the injected clock: a test's clock that jumps ahead
    /// would spin it.
    private func keepLease(
        _ runID: String, destination d: MachineHeartbeatService.Destination, machineID: String, token: String?
    ) -> Task<Void, Never> {
        let transport = self.transport
        return Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.leaseRenewal))
                if Task.isCancelled { return }
                guard let request = CorveilDispatchAPI.heartbeat(
                    baseURL: d.baseURL, credential: token ?? d.apiKey, runID: runID,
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
    private func resumeUnfinished(machineID: String) {
        for entry in ledger.entries() where !entry.state.finished {
            guard let d = destinations.first(where: { $0.id == entry.destinationID }) else { continue }
            let task = Task { [weak self] in
                guard let self else { return }
                await self.resume(entry, destination: d, machineID: machineID)
            }
            running[entry.runID] = task
        }
    }

    /// The error an orphaned entry is closed with.
    static let orphanError = "its Corveil destination left this machine's config before the run finished"

    /// Close unfinished entries nothing will finish: no task owns them, their
    /// destination left the config (so ``resumeUnfinished(machineID:)``
    /// skipped them, and there is no key to complete them with), and they
    /// were claimed longer ago than the session timeout plus a lease, by
    /// which time Corveil has failed the run when its lease lapsed. Without
    /// this they would stay in flight in `dispatch-get` forever, and a
    /// `starting` one would hold a place in the hourly budget.
    private func closeOrphans() {
        let cutoff = now().addingTimeInterval(-(Self.sessionTimeout + TimeInterval(Self.leaseSeconds)))
        let live = Set(destinations.map(\.id))
        for var entry in ledger.entries()
        where !entry.state.finished && running[entry.runID] == nil && !live.contains(entry.destinationID)
            && entry.claimedAt < cutoff {
            entry.state = .failed
            entry.error = Self.orphanError
            entry.finishedAt = now()
            save(entry)
            log("[dispatch] run \(entry.runID) closed here: \(Self.orphanError); "
                + "Corveil failed it when its lease lapsed")
        }
    }

    private func resume(
        _ start: DispatchLedgerEntry, destination d: MachineHeartbeatService.Destination, machineID: String
    ) async {
        var entry = start
        if let id = entry.sessionID.flatMap(UUID.init(uuidString:)) {
            let name = await effects.sessionName(id) ?? entry.sessionName ?? ""
            await finish(&entry, session: (id, name), destination: d, machineID: machineID, token: nil)
            return
        }
        if let existing = await effects.sessionForRun(entry.runID) {
            await finish(&entry, session: existing, destination: d, machineID: machineID, token: nil)
            return
        }
        let mode = entry.mode.flatMap(MachineDispatchMode.init(rawValue:))
        if entry.state == .started, mode == .work || mode == .explore, let url = entry.url,
           let canonical = try? MCPSpawnURL.parse(url, expecting: .issue).canonical,
           let workspace = entry.workspace,
           let session = await waitForWorkSession(url: canonical, workspace: workspace, since: entry.claimedAt) {
            await effects.mark(session.id, entry.runID, entry.requestedBy)
            await finish(&entry, session: session, destination: d, machineID: machineID, token: nil)
            return
        }
        await fail(&entry, "crowd restarted before the session was confirmed", destination: d,
                   machineID: machineID, token: nil)
    }

    // MARK: - Approval

    struct ApprovalError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The operator's Approve: claim the run and start it. Budget and
    /// concurrency don't hold an approved run back (the operator chose it),
    /// but it counts toward both.
    func approve(runID raw: String) async throws -> [String: JSONValue] {
        let runID = raw.lowercased()
        guard let waiting = pending[runID] else {
            throw ApprovalError(message: "no dispatch run \(runID) is waiting for approval on this machine")
        }
        guard let d = destinations.first(where: { $0.id == waiting.destinationID }) else {
            pending[runID] = nil
            throw ApprovalError(message: "run \(runID)'s Corveil destination is gone from the config")
        }
        let record = identity.current()
        // Fail closed: nothing starts unless dispatch is on right now, not
        // just at the last poll (the card can outlive a disable by a poll).
        guard let config = loadConfig(devRoot) else {
            throw ApprovalError(message: "this machine's config can't be read right now, so run \(runID) wasn't "
                + "started; try again")
        }
        if let off = Self.idleReason(config: config, settings: record.dispatch) {
            pending[runID] = nil
            throw ApprovalError(message: "run \(runID) wasn't started: \(off)")
        }
        guard let settings = record.dispatch else {
            throw ApprovalError(message: "run \(runID) wasn't started: dispatch isn't enabled on this machine")
        }
        // The allowlist may have changed since the card went up.
        if case .refuse(let check, let reason) = MachineDispatchPolicy.decide(waiting.run, context: .init(
                machineID: record.machineID, settings: settings, userID: states[d.id]?.userID,
                destinationWorkspaces: d.workspaces, config: config,
                installedAgents: agentKinds(), startsLastHour: 0)) {
            throw ApprovalError(message: "run \(runID) no longer passes this machine's checks (\(check)): \(reason)")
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
        await complete(runID, destination: d, machineID: machineID, token: claimed.token, error: text)
        return ["ok": .bool(true), "run_id": .string(runID), "status": .string("declined")]
    }

    // MARK: - Status

    /// `machine-dispatch-get`'s view of the poller.
    func status() -> [String: JSONValue] {
        var body: [String: JSONValue] = [
            "active": .bool(idleReason == nil),
            "idle_reason": idleReason.map(JSONValue.string) ?? .null,
        ]
        body["destinations"] = .array(states.values.sorted { $0.baseURL < $1.baseURL }.map { s in
            .object([
                "base_url": .string(s.baseURL),
                "workspaces": .array(s.workspaces.map(JSONValue.string)),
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
        ])
    }

    static func iso(_ date: Date?) -> JSONValue {
        guard let date else { return .null }
        return .string(ISO8601DateFormatter().string(from: date))
    }

    // MARK: - HTTP

    /// Send `request`. Nil (logged, backed off) when it couldn't be built or
    /// sent.
    private func send(_ request: URLRequest?, _ d: MachineHeartbeatService.Destination) async -> CorveilReply? {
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

    private func succeeded(_ d: MachineHeartbeatService.Destination) {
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

    private func failed(_ d: MachineHeartbeatService.Destination, reply: CorveilReply?, message: String? = nil) {
        guard var state = states[d.id] else { return }
        let at = now()
        let text = redacted(reply?.errorText ?? message ?? "failed", d)
        state.lastError = text
        if reply?.featureDisabled == true {
            if state.paused == nil {
                log("[dispatch] Corveil's dispatch is off for \(redacted(d.baseURL, d)) (\(text)); checked again hourly")
            }
            state.paused = "feature_disabled"
            state.nextPollAt = at.addingTimeInterval(MachineHeartbeat.pausedRetry)
        } else {
            if reply?.status == 401 {
                rereadKeys = true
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

    private func nextWait() -> TimeInterval {
        let at = now()
        guard let soonest = states.values.compactMap(\.nextPollAt).min() else { return Self.pollInterval }
        return min(Self.pollInterval, max(1, soonest.timeIntervalSince(at)))
    }

    private func redacted(_ text: String, _ d: MachineHeartbeatService.Destination) -> String {
        MachineHeartbeat.redacting(text, destinations.map(\.apiKey) + [d.apiKey])
    }

    static func userID(_ body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let id = object["user_id"] as? String, !id.isEmpty else { return nil }
        return id
    }

    static func describe(_ plan: DispatchPlan) -> String {
        var text = "\(plan.mode.rawValue) in workspace \(plan.workspace)"
        if let url = plan.url { text += " (\(url))" }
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
