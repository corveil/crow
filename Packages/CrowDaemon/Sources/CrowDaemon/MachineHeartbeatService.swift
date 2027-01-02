import CrowCore
import CrowPersistence
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What the heartbeat says about this machine besides its id, read fresh on
/// each pass (crow#1821). Injected for tests.
struct MachineHostFacts: Sendable, Equatable {
    /// The short host name: the label until `crow machine label` sets one.
    var defaultLabel: String
    var os: String
    var arch: String
    /// No battery: a desktop or server that stays up.
    var alwaysOn: Bool

    static func live() -> MachineHostFacts {
        MachineHostFacts(
            defaultLabel: MachineHost.shortHostName(), os: MachineHost.osDescription(),
            arch: MachineHost.architecture(), alwaysOn: !MachineHost.hasBattery())
    }
}

/// The machine heartbeat (crow#1821): while `machines.identity` is on, every
/// 30 s, `PUT {base}/api/crow/machines/{machine_id}` to each distinct Corveil
/// destination of the workspaces that upload session logs.
///
/// A destination is what log sync uploads to: the base URL and Corveil key of
/// an opted-in workspace's gateway (`LogSyncCollector.resolvedUpload`), never
/// a browser-writable field. Two workspaces on one gateway are one
/// destination; two org keys on one base URL are two, because Corveil keeps a
/// registry per org.
///
/// - **Off by default.** With the flag off, nothing is sent and the
///   destinations are forgotten. A config that can't be read is not off: the
///   pass sends nothing and keeps every pause and backoff.
/// - **Failures back off**, doubling from 60 s to 15 minutes. A 401 also has
///   the keys read again on the next pass, so a key rotated behind an
///   `op://` reference is picked up without a restart.
/// - **`feature_disabled` pauses** the destination (Corveil's `crow_machines`
///   is off for that org), as does a 409 (the id belongs to another member).
///   A pause is logged once and lifts when the flag or that destination's
///   workspace config changes, or crowd restarts. A `feature_disabled` one is also checked
///   again every hour, so an org that turns the registry on reaches running
///   machines unprompted.
/// - **No key in any log line.** Every line is redacted against the keys it
///   could hold; the status never holds one.
actor MachineHeartbeatService {
    /// One place heartbeats go. `id` hashes the base URL and the key, so a
    /// status never needs the key to name it.
    struct Destination: Sendable, Equatable {
        let id: String
        let baseURL: String
        let apiKey: String
        let workspaces: [String]
        /// A digest of what this destination was built from: the flag's trial
        /// and its own workspaces' names and gateways. Only a change here
        /// lifts its pause and backoff.
        var inputs: String = ""
    }

    /// How one destination is doing, as `crow machine show` reports it.
    struct DestinationStatus: Sendable, Equatable {
        var baseURL: String
        var workspaces: [String]
        var lastOKAt: Date?
        var lastAttemptAt: Date?
        var lastError: String?
        var consecutiveFailures = 0
        var nextAttemptAt: Date?
        /// `feature_disabled` or `conflict` while paused.
        var paused: String?
    }

    /// How long to wait before re-reading a gateway key that didn't resolve
    /// (a locked 1Password, say). A resolved one is re-read only when the
    /// workspace config changes, so `op read` doesn't run every 30 s.
    static let unresolvedRetry: TimeInterval = 5 * 60

    /// How soon to look again when `config.json` can't be read (caught
    /// mid-write, say). Nothing is sent and no state is dropped meanwhile.
    static let unreadableConfigRetry: TimeInterval = 5

    let devRoot: String
    private let identity: MachineIdentityStore
    private let transport: any MachineHeartbeatTransport
    private let loadConfig: @Sendable (String) -> AppConfig?
    /// The Corveil keys read so far: one gateway's rejected key or unreadable
    /// reference never costs another gateway its key (crow#1824).
    private let keys: GatewayKeys
    private let now: @Sendable () -> Date
    private let hostFacts: @Sendable () -> MachineHostFacts
    private let agentKinds: @Sendable () -> [String]
    private let crowVersion: @Sendable () -> String
    /// This machine's cores, CPU and memory (crow#1832), sent while
    /// `machines.picker` is on. crowd passes the sampler the picker shares.
    private let resources: @Sendable () -> HostResources?
    /// This machine's tailnet address, asked for while `machines.tailnet` is
    /// on (``TailnetPeerService/webURL()``).
    private let webURL: @Sendable () async -> String?
    private let log: @Sendable (String) -> Void

    private var enabled = false
    private var destinations: [Destination] = []
    private var states: [String: DestinationStatus] = [:]
    private var signature: String?
    private var anyUnresolved = false
    /// The `op://` reads in flight, by reference, off the heartbeat's path:
    /// a pass doesn't wait for them.
    private var keyReads: [String: Task<Void, Never>] = [:]
    /// The over-long names last logged for each destination, so each set is
    /// logged once.
    private var loggedTooLong: [String: [String]] = [:]

    init(
        devRoot: String,
        identity: MachineIdentityStore = .shared,
        transport: any MachineHeartbeatTransport = URLSessionHeartbeatTransport(),
        loadConfig: @escaping @Sendable (String) -> AppConfig? = { ConfigStore.loadConfig(devRoot: $0) },
        resolveSecret: @escaping @Sendable (String) -> String? = { GatewayResolver.opRead($0) },
        now: @escaping @Sendable () -> Date = { Date() },
        hostFacts: @escaping @Sendable () -> MachineHostFacts = { .live() },
        agentKinds: @escaping @Sendable () -> [String] = {
            AgentRegistry.shared.allKnownAgents().filter(\.available).map(\.agent.kind.rawValue)
        },
        crowVersion: @escaping @Sendable () -> String = { CrowVersionHeader.current ?? "unknown" },
        resources: (@Sendable () -> HostResources?)? = nil,
        webURL: @escaping @Sendable () async -> String? = { nil },
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) }
    ) {
        self.devRoot = devRoot
        self.identity = identity
        self.transport = transport
        self.loadConfig = loadConfig
        self.keys = GatewayKeys(resolve: resolveSecret, now: now)
        self.now = now
        self.hostFacts = hostFacts
        self.agentKinds = agentKinds
        self.crowVersion = crowVersion
        self.resources = resources ?? {
            let sampler = HostResourceSampler.live()
            return { sampler.sample() }
        }()
        self.webURL = webURL
        self.log = log
    }

    /// Run the loop for the life of crowd. Each pass says how long to sleep:
    /// until the next destination is due, at most the interval.
    nonisolated func start() -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                let wait = await self.tick(waitForKeys: false)
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// Whether the last pass found `machines.identity` on.
    var isEnabled: Bool { enabled }

    /// Each destination's state, ordered by base URL then workspaces.
    func statuses() -> [DestinationStatus] {
        states.values.sorted {
            ($0.baseURL, $0.workspaces.joined(separator: ",")) < ($1.baseURL, $1.workspaces.joined(separator: ","))
        }
    }

    /// One pass: read config, send to every destination that is due, and
    /// return the seconds until the next pass. crowd's loop doesn't wait for
    /// `op://` reads (`waitForKeys: false`); a test's pass does.
    @discardableResult
    func tick(waitForKeys: Bool = true) async -> TimeInterval {
        // Unreadable is not off: dropping the state here would lift every
        // pause and backoff on a config caught mid-write.
        guard let config = loadConfig(devRoot) else { return Self.unreadableConfigRetry }
        guard ExperimentFlags.isOn(.machinesIdentity, in: config) else {
            if enabled { log("[machine] machines.identity is off: no heartbeat is sent") }
            enabled = false
            destinations = []
            states = [:]
            signature = nil
            loggedTooLong = [:]
            return MachineHeartbeat.interval
        }
        if !enabled { log("[machine] machines.identity is on: heartbeats start") }
        enabled = true
        await refreshDestinations(config, waitForKeys: waitForKeys)

        let started = now()
        let due = destinations.filter { d in
            guard let state = states[d.id] else { return false }
            // A pause with no next attempt (a conflict) waits for a change.
            if state.paused != nil, state.nextAttemptAt == nil { return false }
            return (state.nextAttemptAt ?? .distantPast) <= started
        }
        if !due.isEmpty {
            let record = identity.current()
            let facts = hostFacts()
            let kinds = agentKinds()
            let version = crowVersion()
            let dispatchOn = ExperimentFlags.isOn(.machinesDispatch, in: config)
            // One sample per pass, the same for every destination. Off the
            // cooperative pool: the first one may wait a moment between two
            // CPU readings.
            let sample: HostResources?
            if ExperimentFlags.isOn(.machinesPicker, in: config) {
                let read = resources
                sample = await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async { continuation.resume(returning: read()) }
                }
            } else {
                sample = nil
            }
            let address = ExperimentFlags.isOn(.machinesTailnet, in: config) ? await webURL() : nil
            for destination in due {
                await beat(destination, record: record, facts: facts, kinds: kinds, version: version,
                           dispatch: dispatchOn ? Self.dispatchAdvert(record.dispatch, destination: destination) : nil,
                           resources: sample, webURL: address)
            }
        }
        return nextWait()
    }

    // MARK: - Destinations

    /// Build the destinations from the keys read so far (``GatewayKeys``),
    /// and start reading the `op://` references that need it: never read, a
    /// key a destination answered 401 to (it may have been rotated behind the
    /// same reference; that destination's only), or one whose read failed
    /// ``unresolvedRetry`` ago. The reads run in the background, so `op read`
    /// (which can take seconds) never holds a pass up, and a later pass picks
    /// up what they read. A destination whose own inputs changed (the flag's
    /// trial, or one of its workspaces' names or gateways) gets its pause and
    /// backoff lifted: something the operator did may have fixed it. A change
    /// to another org's workspace lifts nothing here.
    private func refreshDestinations(_ config: AppConfig, waitForKeys: Bool) async {
        let sig = Self.signature(config)
        var resolution = keys.destinations(in: config)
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
            resolution = keys.destinations(in: config)
        }
        let resolved = resolution.list, unresolved = resolution.unresolved
        let previousInputs = Dictionary(destinations.map { ($0.id, $0.inputs) }, uniquingKeysWith: { first, _ in first })
        destinations = resolved
        anyUnresolved = unresolved
        signature = sig

        var next: [String: DestinationStatus] = [:]
        for d in resolved {
            var state = states[d.id] ?? DestinationStatus(baseURL: d.baseURL, workspaces: d.workspaces)
            state.workspaces = d.workspaces
            if let before = previousInputs[d.id], before != d.inputs {
                state.paused = nil
                state.consecutiveFailures = 0
                state.nextAttemptAt = nil
            }
            next[d.id] = state
        }
        states = next
        loggedTooLong = loggedTooLong.filter { next[$0.key] != nil }
    }

    private func keyReadDone(_ reference: String) {
        keyReads[reference] = nil
    }

    /// The opted-in workspaces' destinations, grouped. The second value is
    /// true when an opted-in workspace's Corveil key is an `op://` reference
    /// that didn't resolve: the only failure a later read can fix. A gateway
    /// with no Corveil key header (not a Corveil gateway) or no base URL will
    /// never resolve, so it isn't retried.
    static func destinations(
        in config: AppConfig, resolveSecret: (String) -> String?
    ) -> ([Destination], Bool) {
        var byID: [String: (baseURL: String, apiKey: String, workspaces: [String], lines: [String])] = [:]
        var unresolved = false
        for workspace in config.workspaces where workspace.uploadSessionLogs {
            guard let upload = LogSyncCollector.resolvedUpload(for: workspace, resolveSecret: resolveSecret) else {
                if let gateway = workspace.gateway, hasKeyReference(gateway) { unresolved = true }
                continue
            }
            let base = upload.baseURL.hasSuffix("/") ? String(upload.baseURL.dropLast()) : upload.baseURL
            let id = SHA256Digest.hex(Array("\(base)\n\(upload.apiKey)".utf8))
            byID[id, default: (base, upload.apiKey, [], [])].workspaces.append(workspace.name)
            byID[id]?.lines.append(workspaceLine(workspace))
        }
        let flag = flagLine(config)
        let list = byID.map { id, value in
            Destination(
                id: id, baseURL: value.baseURL, apiKey: value.apiKey, workspaces: value.workspaces.sorted(),
                inputs: SHA256Digest.hex(Array(([flag] + value.lines.sorted()).joined(separator: "\n").utf8)))
        }.sorted { ($0.baseURL, $0.id) < ($1.baseURL, $1.id) }
        return (list, unresolved)
    }

    /// Whether a gateway with a base URL names its Corveil key by an `op://`
    /// reference, under one of the headers log sync reads the key from.
    static func hasKeyReference(_ gateway: WorkspaceGateway) -> Bool {
        guard !gateway.baseURL.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        let byLowerName = Dictionary(
            gateway.customHeaders.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        return LogSyncCollector.corveilKeyHeaderNames.contains { name in
            byLowerName[name]?.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("op://") == true
        }
    }

    /// A digest of everything the destinations depend on: the flag's trial and
    /// the opted-in workspaces' names and gateways (raw header values, so an
    /// `op://` reference isn't read to compute it).
    static func signature(_ config: AppConfig) -> String {
        let parts = [flagLine(config)]
            + config.workspaces.filter(\.uploadSessionLogs).map(workspaceLine)
        return SHA256Digest.hex(Array(parts.joined(separator: "\n").utf8))
    }

    private static func flagLine(_ config: AppConfig) -> String {
        "flag:" + (config.experiments[ExperimentSpec.machinesIdentity.key]?.startedAt
            .map { String($0.timeIntervalSince1970) } ?? "-")
    }

    private static func workspaceLine(_ workspace: WorkspaceInfo) -> String {
        var line = "ws:\(workspace.id.uuidString):\(workspace.name)"
        if let gateway = workspace.gateway {
            line += "|\(gateway.baseURL)"
            for (key, value) in gateway.customHeaders.sorted(by: { $0.key < $1.key }) {
                line += "|\(key)=\(value)"
            }
        }
        return line
    }

    // MARK: - One heartbeat

    /// What a heartbeat to `destination` says about dispatch (crow#1824),
    /// sent only while `machines.dispatch` is on: off, or on for the opted-in
    /// workspaces this destination serves. A workspace on another org's
    /// gateway isn't named to this one.
    static func dispatchAdvert(
        _ settings: MachineDispatchSettings?, destination: Destination
    ) -> MachineHeartbeatBody.Capabilities.Dispatch {
        guard let settings, settings.enabled else { return .init(enabled: false, workspaces: [], kinds: []) }
        var advert = settings.advert
        advert.workspaces = advert.workspaces.filter(destination.workspaces.contains)
        return advert
    }

    private func beat(
        _ destination: Destination, record: MachineIdentityRecord, facts: MachineHostFacts,
        kinds: [String], version: String, dispatch: MachineHeartbeatBody.Capabilities.Dispatch? = nil,
        resources: HostResources? = nil, webURL: String? = nil
    ) async {
        let at = now()
        // `crow machine set --always-on` (crow#1832) overrides the battery rule.
        let body = MachineHeartbeatBody(
            label: MachineIdentity.effectiveLabel(record, defaultLabel: facts.defaultLabel),
            os: facts.os, arch: facts.arch, crowVersion: version, alwaysOn: record.alwaysOn ?? facts.alwaysOn,
            capabilities: .init(workspaces: destination.workspaces, agentKinds: kinds, dispatch: dispatch),
            resources: resources, webURL: webURL)
        noteTooLong(body, for: destination)
        let result: MachineHeartbeatResult
        if let request = MachineHeartbeat.makeRequest(
            baseURL: destination.baseURL, apiKey: destination.apiKey, machineID: record.machineID, body: body) {
            do {
                let (status, data) = try await transport.perform(request)
                result = MachineHeartbeat.classify(status: status, body: data)
            } catch {
                result = .transient(status: nil, message: Self.describe(error))
            }
        } else {
            result = .rejected(status: 0, message: "the gateway's base URL is not an http(s) URL")
        }
        apply(result, to: destination, at: at, machineID: record.machineID)
    }

    private func apply(_ result: MachineHeartbeatResult, to destination: Destination, at: Date, machineID: String) {
        // Dropped while the request was in flight (the flag went off).
        guard var state = states[destination.id] else { return }
        let base = destination.baseURL
        // Every key crowd holds, not only this destination's: a line must not
        // carry one whichever server echoed it.
        let secrets = destinations.map(\.apiKey) + [destination.apiKey]
        state.lastAttemptAt = at
        if result == .ok {
            if state.lastOKAt == nil {
                log(redacted("[machine] registered \(machineID) with \(base)", secrets))
            } else if let paused = state.paused {
                log(redacted("[machine] heartbeat to \(base) ok again after a pause (\(paused))", secrets))
            } else if state.consecutiveFailures > 0 {
                log(redacted("[machine] heartbeat to \(base) ok after \(state.consecutiveFailures) failure(s)", secrets))
            }
            state.paused = nil
            state.lastOKAt = at
            state.lastError = nil
            state.consecutiveFailures = 0
            state.nextAttemptAt = at.addingTimeInterval(MachineHeartbeat.interval)
        } else if result.pauses {
            let text = redacted(result.errorText ?? "paused", secrets)
            let reason = result == .featureDisabled ? "feature_disabled" : "conflict"
            let wasPaused = state.paused == reason
            state.paused = reason
            state.lastError = text
            state.consecutiveFailures = 0
            // feature_disabled is checked again hourly; a conflict waits for
            // a change, since this member can't take the id back.
            state.nextAttemptAt = result == .featureDisabled ? at.addingTimeInterval(MachineHeartbeat.pausedRetry) : nil
            // Logged once: an hourly check that finds it still off says nothing.
            if !wasPaused {
                let until = result == .featureDisabled
                    ? "checked again hourly, and lifted when machines.identity or the workspace config changes"
                    : "until machines.identity or the workspace config changes"
                log("[machine] heartbeat to \(redacted(base, secrets)) paused (\(text)); \(until)")
            }
        } else {
            state.consecutiveFailures += 1
            // This destination's key only: no other destination's is read again.
            if case .rejected(status: 401, _) = result { keys.reject(destination.apiKey) }
            // A paused destination's check that fails keeps the hourly pace.
            let wait = state.paused == nil
                ? MachineHeartbeat.delay(afterFailures: state.consecutiveFailures)
                : MachineHeartbeat.pausedRetry
            let text = redacted(result.errorText ?? "failed", secrets)
            state.lastError = text
            state.nextAttemptAt = at.addingTimeInterval(wait)
            log("[machine] heartbeat to \(redacted(base, secrets)) failed (\(text)); "
                + "\(state.consecutiveFailures) in a row, next try in \(Int(wait)) s")
        }
        states[destination.id] = state
    }

    /// Say once which workspace names or agent kinds this destination's
    /// heartbeat leaves out for being longer than Corveil accepts.
    private func noteTooLong(_ body: MachineHeartbeatBody, for destination: Destination) {
        let left = MachineHeartbeat.tooLong(body)
        let names = left.workspaces + left.agentKinds
        guard loggedTooLong[destination.id, default: []] != names else { return }
        loggedTooLong[destination.id] = names
        guard !names.isEmpty else { return }
        var parts: [String] = []
        if !left.workspaces.isEmpty {
            parts.append("workspace name(s) over \(MachineHeartbeat.maxWorkspaceNameBytes) bytes: "
                + left.workspaces.joined(separator: ", "))
        }
        if !left.agentKinds.isEmpty {
            parts.append("agent kind(s) over \(MachineHeartbeat.maxAgentKindBytes) bytes: "
                + left.agentKinds.joined(separator: ", "))
        }
        let secrets = destinations.map(\.apiKey) + [destination.apiKey]
        log(redacted("[machine] heartbeat to \(destination.baseURL) leaves out "
            + parts.joined(separator: "; ") + " (Corveil refuses longer ones)", secrets))
    }

    private func redacted(_ text: String, _ secrets: [String]) -> String {
        MachineHeartbeat.redacting(text, secrets)
    }

    /// The seconds until the next destination is due: at least 1, at most the
    /// interval, so a new destination or the flag going off is seen within one.
    private func nextWait() -> TimeInterval {
        let at = now()
        let soonest = states.values.compactMap(\.nextAttemptAt).min()
        guard let soonest else { return MachineHeartbeat.interval }
        return min(MachineHeartbeat.interval, max(1, soonest.timeIntervalSince(at)))
    }

    /// A transport error, short: the URL error's code name, never its URL.
    static func describe(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return "timed out"
            case .cannotFindHost, .dnsLookupFailed: return "host not found"
            case .cannotConnectToHost: return "could not connect"
            case .notConnectedToInternet, .networkConnectionLost: return "offline"
            case .secureConnectionFailed, .serverCertificateUntrusted: return "TLS failed"
            default: return "URL error \(urlError.code.rawValue)"
            }
        }
        return "transport error"
    }
}
