import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The live-state push (crow#1825): while `machines.fleet` and
/// `machines.identity` are on, crowd sends each Corveil destination a snapshot
/// of its own workspaces' live sessions, for Corveil's Crows page.
///
/// - **What goes where.** A destination is the heartbeat's: the base URL and
///   key of the workspaces that upload session logs
///   (`MachineHeartbeatService.destinations`). Each gets only the sessions of
///   its own workspaces (a work session by its worktree, an extra Manager by
///   its workspace tag, as log sync decides), the decision pages those
///   sessions registered, and the reviews in its workspaces' repos. Nothing
///   from any other workspace, and nothing from the primary Manager.
/// - **When.** After an `EventHub` change, at most one build per
///   ``FleetPush/debounce`` (15 s); a destination whose body didn't change is
///   skipped. Every ``FleetPush/keepAlive`` (5 minutes) the snapshot goes out
///   anyway, so Corveil keeps reading it as live.
/// - **Failures** back off as the heartbeat does, from 60 s doubling to 15
///   minutes. A 401 has the keys read again. `feature_disabled` (Corveil's
///   Crows page off for the org) pauses the destination, logged once, and is
///   checked hourly; a flag or workspace change lifts it.
/// - **Off** sends nothing. A config that can't be read is not off: the pass
///   sends nothing and keeps every pause and backoff.
/// - **No key in any log line**, and none in the body: every string in it goes
///   through `ActivityScrubber` with every destination's key.
actor FleetPushService {
    typealias Destination = MachineHeartbeatService.Destination

    /// How one destination is doing, as `crow machine show` reports it.
    struct DestinationStatus: Sendable, Equatable {
        var baseURL: String
        var workspaces: [String]
        var lastOKAt: Date?
        var lastAttemptAt: Date?
        var lastError: String?
        var consecutiveFailures = 0
        /// When a failing or paused destination is tried again.
        var nextAttemptAt: Date?
        /// `feature_disabled` while paused.
        var paused: String?
        /// The last snapshot Corveil accepted: how many sessions it carried,
        /// and whether its content fields had to go to fit.
        var sessionsSent: Int?
        var contentDropped = false
        /// A digest of the last body Corveil accepted, so an unchanged one
        /// isn't sent again before the keep-alive.
        var lastBodyDigest: String?
    }

    /// What `crow machine fleet-preview` prints, and what the next push to
    /// that destination would send.
    struct Preview: Sendable {
        var baseURL: String
        var workspaces: [String]
        var flagOn: Bool
        var fitted: FleetSnapshot.Fitted
    }

    struct PreviewError: Error, Sendable, Equatable {
        let message: String
    }

    /// An RPC the push reads answered with an error.
    struct ReadError: Error, Sendable, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    static let unreadableConfigRetry: TimeInterval = 5
    /// The longest the loop sleeps, so a flag or workspace change is seen
    /// without an `EventHub` change.
    static let maxWait: TimeInterval = MachineHeartbeat.interval

    let devRoot: String
    private let identity: MachineIdentityStore
    private let transport: any MachineHeartbeatTransport
    private let loadConfig: @Sendable (String) -> AppConfig?
    private let resolveSecret: @Sendable (String) -> String?
    private let now: @Sendable () -> Date
    private let homeDirectory: String?
    private let log: @Sendable (String) -> Void

    private var invoke: MCPInvoke?
    private var enabled = false
    private var destinations: [Destination] = []
    private var states: [String: DestinationStatus] = [:]
    private var signature: String?
    private var resolvedAt: Date?
    private var anyUnresolved = false
    private var rereadKeys = false
    /// Bumped on every change; a build covers the changes up to the count it
    /// read, so one that lands mid-build still gets its own.
    private var changeCount = 0
    private var builtCount = -1
    private var lastBuildAt: Date?
    /// What was last logged about a destination's fitting, so it's said once.
    private var loggedFit: [String: String] = [:]
    private var loggedReadFailure = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var timer: Task<Void, Never>?
    private var sleepingUntil: Date?

    init(
        devRoot: String,
        identity: MachineIdentityStore = .shared,
        transport: any MachineHeartbeatTransport = URLSessionHeartbeatTransport(),
        loadConfig: @escaping @Sendable (String) -> AppConfig? = { ConfigStore.loadConfig(devRoot: $0) },
        resolveSecret: @escaping @Sendable (String) -> String? = { GatewayResolver.opRead($0) },
        now: @escaping @Sendable () -> Date = { Date() },
        homeDirectory: String? = NSHomeDirectory(),
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) }
    ) {
        self.devRoot = devRoot
        self.identity = identity
        self.transport = transport
        self.loadConfig = loadConfig
        self.resolveSecret = resolveSecret
        self.now = now
        self.homeDirectory = homeDirectory
        self.log = log
    }

    /// Hand the service the RPCs it reads, once crowd's router exists (the
    /// router serves `machine-fleet-preview`, which needs the service).
    func attach(_ invoke: @escaping MCPInvoke) {
        self.invoke = invoke
    }

    /// Run the loop for the life of crowd: each pass says how long to sleep,
    /// and a change ends the sleep early.
    nonisolated func start() -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                let wait = await self.tick()
                await self.sleep(upTo: wait)
            }
        }
    }

    /// Something may have changed (an `EventHub` frame): the next pass
    /// builds a snapshot, no sooner than ``FleetPush/debounce`` after the last.
    /// The loop is woken only when it would otherwise sleep past that, so a
    /// burst of frames costs one wake.
    func noteChange() {
        changeCount &+= 1
        guard enabled, let until = sleepingUntil else { return }
        let windowEnd = lastBuildAt.map { $0.addingTimeInterval(FleetPush.debounce) } ?? .distantPast
        if until > windowEnd { wake() }
    }

    /// Whether the last pass found the push on.
    var isEnabled: Bool { enabled }

    /// Each destination's state, ordered by base URL then workspaces.
    func statuses() -> [DestinationStatus] {
        states.values.sorted {
            ($0.baseURL, $0.workspaces.joined(separator: ",")) < ($1.baseURL, $1.workspaces.joined(separator: ","))
        }
    }

    // MARK: - The loop

    private func sleep(upTo seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        sleepingUntil = now().addingTimeInterval(seconds)
        await withCheckedContinuation { continuation in
            waiter = continuation
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                await self?.wake()
            }
        }
    }

    private func wake() {
        timer?.cancel()
        timer = nil
        sleepingUntil = nil
        waiter?.resume()
        waiter = nil
    }

    /// One pass: read config, build a snapshot when one is due, send it to
    /// every destination it is due for, and return the seconds until the next
    /// pass.
    @discardableResult
    func tick() async -> TimeInterval {
        guard let config = loadConfig(devRoot) else { return Self.unreadableConfigRetry }
        guard FleetPush.isOn(in: config) else {
            if enabled { log("[fleet] machines.fleet (or machines.identity) is off: no live state is sent") }
            enabled = false
            destinations = []
            states = [:]
            signature = nil
            loggedFit = [:]
            builtCount = -1
            lastBuildAt = nil
            return Self.maxWait
        }
        if !enabled { log("[fleet] machines.fleet is on: live state goes to Corveil") }
        enabled = true
        await refreshDestinations(config)
        guard let invoke else { return FleetPush.debounce }

        let started = now()
        if let last = lastBuildAt, started.timeIntervalSince(last) < FleetPush.debounce {
            return max(1, FleetPush.debounce - started.timeIntervalSince(last))
        }
        let pending = changeCount != builtCount
        let due = destinations.filter { isDue($0.id, pending: pending, at: started) }
        guard !due.isEmpty else { return nextWait(at: started) }

        let changes = changeCount
        let source: FleetSnapshot.Source
        let workspaces = Self.sessionWorkspaces(config: config, devRoot: devRoot)
        let wanted = Set(destinations.flatMap(\.workspaces).map { $0.lowercased() })
        do {
            source = try await FleetSnapshot.read(invoke) { row in
                workspaces(row).map { wanted.contains($0.lowercased()) } ?? false
            }
            loggedReadFailure = false
        } catch {
            // Never a snapshot without its sessions: Corveil would end them all.
            if !loggedReadFailure { log("[fleet] could not read the sessions; nothing sent (\(error))") }
            loggedReadFailure = true
            lastBuildAt = started
            return FleetPush.debounce
        }
        lastBuildAt = started
        builtCount = changes
        let machineID = identity.current().machineID
        for destination in due {
            let fitted = fittedBody(for: destination, source: source, config: config, at: started)
            await push(fitted, to: destination, machineID: machineID, at: started)
        }
        return nextWait(at: now())
    }

    /// Whether a destination wants a snapshot now: one it hasn't had, a change
    /// since the last build, a keep-alive, or a retry or hourly check whose
    /// time came.
    private func isDue(_ id: String, pending: Bool, at: Date) -> Bool {
        guard let state = states[id] else { return false }
        if let next = state.nextAttemptAt { return next <= at }
        if state.paused != nil { return false }
        guard let ok = state.lastOKAt else { return true }
        return pending || at.timeIntervalSince(ok) >= FleetPush.keepAlive
    }

    /// The seconds until the next destination is due for a keep-alive, a
    /// retry or an hourly check: at least 1, at most ``maxWait``. A change
    /// ends the sleep sooner.
    private func nextWait(at: Date) -> TimeInterval {
        let times = states.values.compactMap { state -> Date? in
            if let next = state.nextAttemptAt { return next }
            if state.paused != nil { return nil }
            return state.lastOKAt.map { $0.addingTimeInterval(FleetPush.keepAlive) } ?? at
        }
        guard let soonest = times.min() else { return Self.maxWait }
        return min(Self.maxWait, max(1, soonest.timeIntervalSince(at)))
    }

    // MARK: - Building

    /// One destination's body, fitted to Corveil's caps.
    private func fittedBody(
        for destination: Destination, source: FleetSnapshot.Source, config: AppConfig, at: Date
    ) -> FleetSnapshot.Fitted {
        let scope = Self.scope(
            for: destination.workspaces, source: source, config: config, devRoot: devRoot,
            secrets: destinations.map(\.apiKey) + DispatchDestination.storedMachineKeys(config),
            homeDirectory: homeDirectory)
        return FleetSnapshot.fit(FleetSnapshot.build(source, scope: scope, now: at))
    }

    /// What a destination with these workspaces may be sent.
    static func scope(
        for workspaces: [String], source: FleetSnapshot.Source, config: AppConfig, devRoot: String,
        secrets: [String], homeDirectory: String?
    ) -> FleetSnapshot.Scope {
        let workspaceOf = sessionWorkspaces(config: config, devRoot: devRoot)
        var bySession: [String: String] = [:]
        for row in source.sessions {
            if let id = row["id"]?.stringValue, let workspace = workspaceOf(row) { bySession[id] = workspace }
        }
        var byRepo: [String: String] = [:]
        for row in source.reviews ?? [] {
            if let repo = row["repo"]?.stringValue, let workspace = config.workspace(forRepoSlug: repo) {
                byRepo[repo] = workspace.name
            }
        }
        return FleetSnapshot.Scope(
            workspaces: workspaces, sessionWorkspaces: bySession, reviewWorkspaces: byRepo,
            secrets: secrets, homeDirectory: homeDirectory)
    }

    /// The configured workspace a `list-sessions` row belongs to, by log
    /// sync's rule: an extra Manager by its workspace tag (the primary, and
    /// any untagged one, by none), any other session by the workspace folder
    /// its primary worktree sits in under the development root. A folder no
    /// configured workspace is named after (`crow-reviews`) is none.
    static func sessionWorkspaces(config: AppConfig, devRoot: String) -> @Sendable ([String: JSONValue]) -> String? {
        let workspaces = config.workspaces
        return { row in
            if row["kind"]?.stringValue == SessionKind.manager.rawValue {
                guard let tag = row["manager_workspace_id"]?.stringValue.flatMap(UUID.init(uuidString:)) else { return nil }
                return workspaces.first { $0.id == tag }?.name
            }
            guard let path = row["worktree_path"]?.stringValue,
                  let folder = SessionService.workspaceName(forWorktreePath: path, devRoot: devRoot)
            else { return nil }
            return workspaces.first { $0.name.lowercased() == folder.lowercased() }?.name
        }
    }

    // MARK: - Sending

    private func push(
        _ fitted: FleetSnapshot.Fitted, to destination: Destination, machineID: String, at: Date
    ) async {
        guard var state = states[destination.id] else { return }
        let digest = SHA256Digest.hex(Array(fitted.data))
        let keepAliveDue = state.lastOKAt.map { at.timeIntervalSince($0) >= FleetPush.keepAlive } ?? true
        let retrying = state.nextAttemptAt != nil
        // Nothing changed for this destination since Corveil last took it.
        if !keepAliveDue, !retrying, digest == state.lastBodyDigest { return }
        noteFit(fitted, for: destination)

        let result: MachineHeartbeatResult
        if let request = FleetPush.makeRequest(
            baseURL: destination.baseURL, apiKey: destination.apiKey, machineID: machineID, body: fitted.data) {
            do {
                let (status, data) = try await transport.perform(request)
                result = FleetPush.classify(status: status, body: data)
            } catch {
                result = .transient(status: nil, message: MachineHeartbeatService.describe(error))
            }
        } else {
            result = .rejected(status: 0, message: "the gateway's base URL is not an http(s) URL")
        }
        // Dropped while the request was in flight (the flag went off).
        guard states[destination.id] != nil else { return }
        state = states[destination.id] ?? state
        apply(result, to: destination, state: &state, fitted: fitted, digest: digest, at: at)
        states[destination.id] = state
    }

    private func apply(
        _ result: MachineHeartbeatResult, to destination: Destination, state: inout DestinationStatus,
        fitted: FleetSnapshot.Fitted, digest: String, at: Date
    ) {
        let secrets = destinations.map(\.apiKey) + [destination.apiKey]
        let base = MachineHeartbeat.redacting(destination.baseURL, secrets)
        state.lastAttemptAt = at
        switch result {
        case .ok:
            if let paused = state.paused {
                log("[fleet] push to \(base) ok again after a pause (\(paused))")
            } else if state.consecutiveFailures > 0 {
                log("[fleet] push to \(base) ok after \(state.consecutiveFailures) failure(s)")
            } else if state.lastOKAt == nil {
                log("[fleet] sent \(fitted.sessionCount) session(s) to \(base)")
            }
            state.paused = nil
            state.lastOKAt = at
            state.lastError = nil
            state.consecutiveFailures = 0
            state.nextAttemptAt = nil
            state.sessionsSent = fitted.sessionCount
            state.contentDropped = fitted.droppedContent
            state.lastBodyDigest = digest
        case .featureDisabled:
            let wasPaused = state.paused != nil
            state.paused = "feature_disabled"
            state.lastError = FleetPush.featureDisabledText
            state.consecutiveFailures = 0
            state.nextAttemptAt = at.addingTimeInterval(MachineHeartbeat.pausedRetry)
            if !wasPaused {
                log("[fleet] push to \(base) paused (\(FleetPush.featureDisabledText)); checked again hourly, "
                    + "and lifted when machines.fleet or the workspace config changes")
            }
        default:
            state.consecutiveFailures += 1
            if case .rejected(status: 401, _) = result { rereadKeys = true }
            let wait = state.paused == nil
                ? MachineHeartbeat.delay(afterFailures: state.consecutiveFailures)
                : MachineHeartbeat.pausedRetry
            let text = MachineHeartbeat.redacting(result.errorText ?? "failed", secrets)
            state.lastError = text
            state.nextAttemptAt = at.addingTimeInterval(wait)
            log("[fleet] push to \(base) failed (\(text)); \(state.consecutiveFailures) in a row, next try in \(Int(wait)) s")
        }
    }

    /// Say once what fitting Corveil's caps cost a destination.
    private func noteFit(_ fitted: FleetSnapshot.Fitted, for destination: Destination) {
        var parts: [String] = []
        if fitted.droppedSessions > 0 { parts.append("left out \(fitted.droppedSessions) session(s)") }
        if fitted.droppedContent { parts.append("dropped the content fields") }
        if fitted.droppedSections { parts.append("dropped the pages and reviews") }
        let line = parts.joined(separator: ", ")
        guard loggedFit[destination.id, default: ""] != line else { return }
        loggedFit[destination.id] = line
        guard !line.isEmpty else { return }
        let base = MachineHeartbeat.redacting(destination.baseURL, destinations.map(\.apiKey))
        log("[fleet] the snapshot for \(base) is over Corveil's caps (\(FleetPush.maxSessions) sessions, "
            + "\(FleetPush.maxBodyBytes / 1024) KB): \(line)")
    }

    // MARK: - Destinations

    /// The heartbeat's destinations, re-resolved when the config changed, an
    /// `op://` key didn't resolve and ``MachineHeartbeatService/unresolvedRetry``
    /// passed, or a destination answered 401. A destination whose own inputs
    /// (the two flags' trials, its workspaces' names and gateways) changed gets
    /// its pause and backoff lifted.
    private func refreshDestinations(_ config: AppConfig) async {
        let flag = Self.flagLine(config)
        let sig = MachineHeartbeatService.signature(config) + "\n" + flag
        let changed = sig != signature
        let retry = anyUnresolved
            && (resolvedAt.map { now().timeIntervalSince($0) >= MachineHeartbeatService.unresolvedRetry } ?? true)
        guard changed || retry || rereadKeys else { return }
        rereadKeys = false

        // `op read` can take seconds: off the actor, so `machine-get` answers.
        let resolveSecret = self.resolveSecret
        let (resolved, unresolved) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: MachineHeartbeatService.destinations(in: config, resolveSecret: resolveSecret))
            }
        }
        let previous = Dictionary(destinations.map { ($0.id, $0.inputs) }, uniquingKeysWith: { first, _ in first })
        destinations = resolved.map { d in
            var d = d
            d.inputs = SHA256Digest.hex(Array((d.inputs + "\n" + flag).utf8))
            return d
        }
        anyUnresolved = unresolved
        resolvedAt = now()
        signature = sig

        var next: [String: DestinationStatus] = [:]
        for d in destinations {
            var state = states[d.id] ?? DestinationStatus(baseURL: d.baseURL, workspaces: d.workspaces)
            if state.workspaces != d.workspaces { state.lastBodyDigest = nil }
            state.workspaces = d.workspaces
            if let before = previous[d.id], before != d.inputs {
                state.paused = nil
                state.consecutiveFailures = 0
                state.nextAttemptAt = nil
            }
            next[d.id] = state
        }
        states = next
        loggedFit = loggedFit.filter { next[$0.key] != nil }
    }

    private static func flagLine(_ config: AppConfig) -> String {
        "fleet:" + (config.experiments[ExperimentSpec.machinesFleet.key]?.startedAt
            .map { String($0.timeIntervalSince1970) } ?? "-")
    }

    // MARK: - Preview

    /// What the next push to one destination would send, built now and not
    /// sent. `baseURL` and `workspace` pick the destination; with neither,
    /// there must be exactly one. Works with the flag off too (`flagOn` says
    /// so), so an operator can look before turning it on.
    func preview(baseURL: String?, workspace: String?) async throws -> Preview {
        guard let config = loadConfig(devRoot) else {
            throw PreviewError(message: "config.json could not be read; try again")
        }
        guard let invoke else { throw PreviewError(message: "crowd is still starting; try again") }
        let flagOn = FleetPush.isOn(in: config)
        var candidates: [Destination]
        if enabled, signature != nil {
            candidates = destinations
        } else {
            let resolveSecret = self.resolveSecret
            candidates = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: MachineHeartbeatService.destinations(
                        in: config, resolveSecret: resolveSecret).0)
                }
            }
        }
        let all = candidates
        guard !all.isEmpty else {
            throw PreviewError(message: "No workspace uploads session logs through a Corveil gateway, so nothing "
                + "would be sent. Turn on Upload session logs for a workspace with a Corveil gateway.")
        }
        if let baseURL = baseURL?.trimmingCharacters(in: .whitespaces), !baseURL.isEmpty {
            let wanted = Self.normalizedBase(baseURL)
            candidates = candidates.filter { Self.normalizedBase($0.baseURL) == wanted }
        }
        if let workspace = workspace?.trimmingCharacters(in: .whitespaces), !workspace.isEmpty {
            candidates = candidates.filter { $0.workspaces.contains { $0.lowercased() == workspace.lowercased() } }
        }
        func describe(_ list: [Destination]) -> String {
            list.map { "\($0.baseURL) (\($0.workspaces.joined(separator: ", ")))" }.joined(separator: "; ")
        }
        guard !candidates.isEmpty else {
            throw PreviewError(message: "No destination matches. Destinations: \(describe(all))")
        }
        guard candidates.count == 1, let destination = candidates.first else {
            throw PreviewError(message: "Several destinations match; pick one with --destination or --workspace: "
                + describe(candidates))
        }
        let at = now()
        let workspaceOf = Self.sessionWorkspaces(config: config, devRoot: devRoot)
        let wanted = Set(destination.workspaces.map { $0.lowercased() })
        let source: FleetSnapshot.Source
        do {
            source = try await FleetSnapshot.read(invoke) { row in
                workspaceOf(row).map { wanted.contains($0.lowercased()) } ?? false
            }
        } catch {
            throw PreviewError(message: "Could not read the sessions: \(error)")
        }
        let scope = Self.scope(
            for: destination.workspaces, source: source, config: config, devRoot: devRoot,
            secrets: all.map(\.apiKey) + DispatchDestination.storedMachineKeys(config), homeDirectory: homeDirectory)
        let fitted = FleetSnapshot.fit(FleetSnapshot.build(source, scope: scope, now: at))
        return Preview(baseURL: destination.baseURL, workspaces: destination.workspaces, flagOn: flagOn, fitted: fitted)
    }

    static func normalizedBase(_ url: String) -> String {
        var base = url.trimmingCharacters(in: .whitespaces).lowercased()
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }
}
