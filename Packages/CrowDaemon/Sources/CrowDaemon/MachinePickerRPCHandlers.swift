import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Picking which machine a new session runs on (crow#1832), behind the
// `machines.picker` trial flag.
//
// - `create-manager` with `host` (`crow create-manager --host`,
//   New's Host select): this machine, another of yours by id or
//   label, or `auto`. This machine starts it through `create-manager` as
//   before; another gets it through Corveil dispatch, pinned to it (#1824).
// - `machines-list` (`crow machines list`): with the flag on, each machine's
//   score inputs, its score or why it was skipped, and with `workspace` the
//   machine Automatic would pick.
// - `dispatch-send` (`crow dispatch --host auto`): the scorer picks the
//   machine instead of handing the run to whichever polls first.
// - `machines-weight-set` (`crow machines weight`), `machine-set` (`crow
//   machine set --always-on`) and `machines-picks-get` (`crow machines picks`).
//
// Every pick goes to `{devRoot}/.claude/machine-picks.jsonl`.

// MARK: - The pick log

/// `{devRoot}/.claude/machine-picks.jsonl` (crow#1832): one line per pick, the
/// trial's measure. Past ``maxBytes`` it keeps its newest ``keepLines`` lines.
final class MachinePickLog: @unchecked Sendable {
    static let fileName = "machine-picks.jsonl"
    static let maxBytes = 4 << 20
    static let keepLines = 2000

    let url: URL
    private let lock = NSLock()

    init(devRoot: String) {
        url = URL(fileURLWithPath: devRoot).appendingPathComponent(".claude")
            .appendingPathComponent(Self.fileName)
    }

    func append(_ entry: MachinePickLogEntry) {
        guard let line = entry.line() else { return }
        lock.withLock {
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data((line + "\n").utf8))
            } catch {
                CrowLog.info("[picker] could not write \(url.path): \(error.localizedDescription)")
                return
            }
            trimIfLarge()
        }
    }

    func entries() -> [MachinePickLogEntry] {
        lock.withLock {
            guard let data = try? Data(contentsOf: url) else { return [] }
            return MachinePickLogEntry.parse(String(decoding: data, as: UTF8.self))
        }
    }

    private func trimIfLarge() {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size > Self.maxBytes, let data = try? Data(contentsOf: url) else { return }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").suffix(Self.keepLines)
        try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url, options: .atomic)
    }
}

// MARK: - The picker

/// The picker's shared state and its calls to Corveil (crow#1832). One per
/// router: `machines-list`, `dispatch-send`, `machines-weight-set` and the
/// `create-manager` host route share its key cache, sampler and log.
final class MachineHostPicker: @unchecked Sendable {
    typealias Destination = DispatchDestination

    let devRoot: String
    let identity: MachineIdentityStore
    let transport: any MachineHeartbeatTransport
    let loadConfig: @Sendable (String) -> AppConfig?
    /// `op://` reads kept a few minutes (``DispatchSecretCache``).
    let secrets: DispatchSecretCache
    let log: MachinePickLog
    /// The machine keys whose org was checked (``checkOrg(_:)``).
    private let orgChecked = CheckedDestinations()
    private let sampler: HostResourceSampler?
    let defaultLabel: @Sendable () -> String
    private let defaultAlwaysOn: @Sendable () -> Bool
    let agentKinds: @Sendable () -> [String]
    let now: @Sendable () -> Date

    init(
        devRoot: String,
        identity: MachineIdentityStore = .shared,
        transport: any MachineHeartbeatTransport = URLSessionHeartbeatTransport(),
        loadConfig: @escaping @Sendable (String) -> AppConfig? = { ConfigStore.loadConfig(devRoot: $0) },
        resolveSecret: @escaping @Sendable (String) -> String? = { GatewayResolver.opRead($0) },
        sampler: HostResourceSampler? = nil,
        log: MachinePickLog? = nil,
        defaultLabel: @escaping @Sendable () -> String = { MachineHost.shortHostName() },
        defaultAlwaysOn: @escaping @Sendable () -> Bool = { !MachineHost.hasBattery() },
        agentKinds: @escaping @Sendable () -> [String] = {
            AgentRegistry.shared.allKnownAgents().filter(\.available).map(\.agent.kind.rawValue)
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.devRoot = devRoot
        self.identity = identity
        self.transport = transport
        self.loadConfig = loadConfig
        self.secrets = DispatchSecretCache(resolve: resolveSecret, now: now)
        self.log = log ?? MachinePickLog(devRoot: devRoot)
        self.sampler = sampler
        self.defaultLabel = defaultLabel
        self.defaultAlwaysOn = defaultAlwaysOn
        self.agentKinds = agentKinds
        self.now = now
    }

    private final class CheckedDestinations: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: Set<String> = []
        func contains(_ id: String) -> Bool { lock.withLock { ids.contains(id) } }
        func insert(_ id: String) { lock.withLock { _ = ids.insert(id) } }
    }

    func isOn(_ config: AppConfig) -> Bool { ExperimentFlags.isOn(.machinesPicker, in: config) }

    // MARK: Corveil

    /// The destinations of one key group (``dispatchKeyGroups(_:baseURL:)``),
    /// its `op://` references read off the cooperative pool: `op read` blocks
    /// for up to its timeout.
    func destinations(of group: AppConfig) async -> (list: [Destination], unresolved: Bool) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let (list, unresolved) = DispatchDestination.all(
                    in: group, resolveSecret: self.secrets.resolveSecret)
                continuation.resume(returning: (list, unresolved))
            }
        }
    }

    /// `workspace`'s own gateway destination (``dispatchSendDestination``),
    /// its key read off the pool. Throws, saying why, when it can't be used.
    func destination(forWorkspace name: String, config: AppConfig) async throws -> (workspace: String, destination: Destination) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try dispatchSendDestination(workspace: name, config: config, resolveSecret: self.secrets.resolveSecret)
                })
            }
        }
    }

    func perform(_ request: URLRequest?, _ d: Destination) async throws -> CorveilReply {
        if let problem = d.keyProblem { throw RPCError.applicationError(problem) }
        guard let request else {
            throw RPCError.applicationError("the gateway's base URL is not an http(s) URL")
        }
        do {
            let (status, body) = try await transport.perform(request)
            return CorveilReply(status: status, body: body)
        } catch {
            throw Unanswered(baseURL: d.baseURL, reason: MachineHeartbeatService.describe(error),
                             mayHaveArrived: Self.mayHaveArrived(error))
        }
    }

    /// A first message as another machine gets it: each line break (`\r\n`,
    /// a lone `\r`, or a Unicode line or paragraph separator) becomes `\n`,
    /// since its dispatch policy (`MCPSpawnGuard.promptProblem`) refuses the
    /// others.
    static func dispatchPrompt(_ prompt: String) -> String {
        let scalars = prompt.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.map { s -> Unicode.Scalar in
            switch s.properties.generalCategory {
            case .lineSeparator, .paragraphSeparator: return "\n"
            default: return s == "\r" ? "\n" : s
            }
        }
        return String(String.UnicodeScalarView(scalars))
    }

    /// A request Corveil didn't answer.
    struct Unanswered: LocalizedError {
        let baseURL: String
        let reason: String
        /// False only when the request never left this machine. Otherwise
        /// Corveil may have acted on it, its answer lost.
        let mayHaveArrived: Bool
        var errorDescription: String? { "\(baseURL) didn't answer: \(reason)" }
    }

    /// Whether a transport error leaves the request's fate unknown: not when
    /// the host wasn't found, there was no connection, or TLS refused it.
    static func mayHaveArrived(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return true }
        let neverSent: Set<URLError.Code> = [
            .badURL, .unsupportedURL, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
            .notConnectedToInternet, .secureConnectionFailed, .serverCertificateUntrusted,
            .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
        ]
        return !neverSent.contains(code)
    }

    /// Whether an error reply leaves the request's fate unknown: a 502 or 504
    /// comes from a proxy in front of Corveil that lost Corveil's answer, not
    /// from Corveil.
    static func mayHaveArrived(_ reply: CorveilReply) -> Bool {
        reply.status == 502 || reply.status == 504
    }

    /// Refuses a machine key of another org than the workspace's gateway, or
    /// one whose gateway's org nobody has confirmed, before a prompt is sent
    /// with it (``DispatchDestination/orgProblem(whoami:)``). Asks `whoami`
    /// once for each key that passes.
    func checkOrg(_ d: Destination) async throws {
        guard d.keyKind == .machine, !orgChecked.contains(d.id) else { return }
        let reply = try await perform(CorveilDispatchAPI.whoami(baseURL: d.baseURL, apiKey: d.key), d)
        guard reply.ok else { throw corveilError(reply, d, feature: nil) }
        if let problem = d.orgProblem(whoami: reply.body) {
            throw RPCError.applicationError(problem)
        }
        orgChecked.insert(d.id)
    }

    /// An error reply as an RPC error. `feature` is the Corveil switch behind
    /// the route that was asked, named when the reply says it is off; nil for
    /// a route behind none.
    func corveilError(_ reply: CorveilReply, _ d: Destination, feature: CorveilFeature?) -> RPCError {
        let text = MachineHeartbeat.redacting(d.errorText(reply), [d.key])
        if reply.featureDisabled {
            return .applicationError("\(CorveilFeature.offText(feature)) (\(text))")
        }
        return .applicationError("\(d.baseURL) answered \(text)")
    }

    /// Queues a run on `d` (`create-manager --host`, `spawn-child --host`) and
    /// returns Corveil's answer, its `run_id` among it. When the answer is
    /// lost (no answer to a request that left this machine, or a 502 or 504
    /// from a proxy in front of Corveil), Corveil may have queued the run, and
    /// a second try would queue another: that throws `outcomeUnknown`, its
    /// text ending `", so " + mayBeQueued`. `record` gets each outcome:
    /// `failed` with its error (a lost answer too, since the trial's shares
    /// count only picks known to have landed), or `queued` with the run id.
    func enqueue(
        _ body: CorveilDispatchAPI.EnqueueBody, on d: Destination, mayBeQueued: String,
        record: (_ outcome: String, _ error: String?, _ runID: String?) -> Void
    ) async throws -> [String: JSONValue] {
        let reply: CorveilReply
        do {
            try await checkOrg(d)
        } catch {
            // Before the run is sent: whatever went wrong, nothing is queued.
            record("failed", error.localizedDescription, nil)
            throw error
        }
        do {
            reply = try await perform(CorveilDispatchAPI.enqueue(baseURL: d.baseURL, apiKey: d.key, body: body), d)
        } catch let lost as Unanswered where lost.mayHaveArrived {
            let text = "Crow didn't hear back from \(lost.baseURL) (\(lost.reason)), so " + mayBeQueued
            record("failed", text, nil)
            throw DaemonRPCError.outcomeUnknown(text)
        } catch {
            record("failed", error.localizedDescription, nil)
            throw error
        }
        guard reply.ok else {
            let error = corveilError(reply, d, feature: .dispatch)
            if Self.mayHaveArrived(reply) {
                let text = "\(error.localizedDescription), so " + mayBeQueued
                record("failed", text, nil)
                throw DaemonRPCError.outcomeUnknown(text)
            }
            record("failed", error.localizedDescription, nil)
            throw error
        }
        let out = (try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]).map(dispatchJSONObject) ?? [:]
        record("queued", nil, out["run_id"]?.stringValue)
        return out
    }

    /// The owner's machines on one destination.
    func machines(_ d: Destination) async throws -> [[String: Any]] {
        let reply = try await perform(CorveilDispatchAPI.machines(baseURL: d.baseURL, apiKey: d.key), d)
        guard reply.ok else { throw corveilError(reply, d, feature: .machines) }
        let object = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
        return (object?["machines"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    }

    /// The key ``allRows(_:sessions:)`` adds to a machine's row: its live
    /// sessions as Corveil has them, or null when they couldn't be read.
    static let sessionsKey = "_sessions"

    /// One destination's live sessions, by the machine's registry id. Corveil
    /// doesn't let a machine key read them, so it isn't sent there (ADR 0057).
    func fleetSessions(_ d: Destination) async throws -> [String: [[String: Any]]] {
        guard d.keyKind == .gateway else {
            throw RPCError.applicationError("workspace \(d.workspaces.joined(separator: ", ")) uses a machine key, "
                + "and Corveil doesn't let one read sessions. Corveil's own Crows page shows them")
        }
        let reply = try await perform(CorveilDispatchAPI.fleet(baseURL: d.baseURL, apiKey: d.key), d)
        guard reply.ok else { throw corveilError(reply, d, feature: .fleet) }
        guard let sessions = CorveilDispatchAPI.parseFleetSessions(reply.body) else {
            throw RPCError.applicationError("\(d.baseURL) sent an answer Crow can't read")
        }
        return sessions
    }

    /// Every gateway's machines, asked at once, each reading its own key: one
    /// slow, locked or silent gateway costs the listing its own wait only.
    /// With `sessions`, each row also gets ``sessionsKey``.
    struct AllRows: @unchecked Sendable {
        var rows: [(baseURL: String, machine: [String: Any])] = []
        var errors: [JSONValue] = []
        /// The destinations whose sessions couldn't be read, as `errors`.
        var sessionErrors: [JSONValue] = []
        var asked = 0
        var unresolved = false
    }

    private struct FleetRead: @unchecked Sendable {
        var byMachine: [String: [[String: Any]]]
    }

    func allRows(_ config: AppConfig, sessions: Bool = false) async -> AllRows {
        let seen = DispatchSeenDestinations()
        let tasks = dispatchKeyGroups(config).map { group in
            Task { () -> AllRows in
                let (list, unresolved) = await self.destinations(of: group)
                var out = AllRows(unresolved: unresolved)
                for d in list where seen.first(d.id) {
                    out.asked += 1
                    // Asked beside the machines, so they wait for no second request.
                    let fleet = sessions ? Task { () -> Result<FleetRead, any Error> in
                        do { return .success(FleetRead(byMachine: try await self.fleetSessions(d))) }
                        catch { return .failure(error) }
                    } : nil
                    do {
                        var rows = try await self.machines(d)
                        if let fleet {
                            switch await fleet.value {
                            case .success(let read):
                                for i in rows.indices {
                                    let id = (rows[i]["id"] as? String)?.lowercased() ?? ""
                                    rows[i][Self.sessionsKey] = read.byMachine[id] ?? []
                                }
                            case .failure(let error):
                                for i in rows.indices { rows[i][Self.sessionsKey] = NSNull() }
                                out.sessionErrors.append(.object([
                                    "base_url": .string(d.baseURL), "error": .string(error.localizedDescription),
                                ]))
                            }
                        }
                        for m in rows { out.rows.append((d.baseURL, m)) }
                    } catch {
                        fleet?.cancel()
                        out.errors.append(.object([
                            "base_url": .string(d.baseURL), "error": .string(error.localizedDescription),
                        ]))
                    }
                }
                return out
            }
        }
        var all = AllRows()
        for task in tasks {
            let part = await task.value
            all.rows += part.rows
            all.errors += part.errors
            all.sessionErrors += part.sessionErrors
            all.asked += part.asked
            all.unresolved = all.unresolved || part.unresolved
        }
        // Two keys on one Corveil list the same machines: a workspace with a
        // machine key beside one still on the gateway key (ADR 0057), say.
        // The one that could read the machine's sessions is kept.
        var listed: [String: Int] = [:]
        var rows: [(baseURL: String, machine: [String: Any])] = []
        for row in all.rows {
            guard let id = row.machine["id"] as? String else { rows.append(row); continue }
            if let i = listed["\(row.baseURL)\n\(id)"] {
                if rows[i].machine[Self.sessionsKey] is NSNull { rows[i] = row }
            } else {
                listed["\(row.baseURL)\n\(id)"] = rows.count
                rows.append(row)
            }
        }
        all.rows = rows
        return all
    }

    // MARK: Candidates

    /// This machine: its own facts and a sample taken now. `.local` for a
    /// session started here; `.dispatch` when `crow dispatch` may send to it,
    /// which takes only what its own opt-in takes.
    func thisMachine(route: MachineCandidate.Route, config: AppConfig) -> MachineCandidate {
        let record = identity.current()
        var dispatch: MachineHeartbeatBody.Capabilities.Dispatch?
        if route == .dispatch {
            let idle = MachineDispatchService.idleReason(config: config, settings: record.dispatch) != nil
            dispatch = idle ? .init(enabled: false, workspaces: [], kinds: [])
                : (record.dispatch?.advert ?? .init(enabled: false, workspaces: [], kinds: []))
        }
        return MachineCandidate(
            machineUID: record.machineID,
            label: MachineIdentity.effectiveLabel(record, defaultLabel: defaultLabel()),
            isThisMachine: true, route: route, online: true,
            alwaysOn: record.alwaysOn ?? defaultAlwaysOn(),
            weight: record.weight(for: record.machineID),
            resources: sampler?.sample(),
            workspaces: config.workspaces.map(\.name), agentKinds: agentKinds(), dispatch: dispatch)
    }

    /// Another machine, from its `GET /api/crow/machines` row. Nil without a
    /// machine id.
    func candidate(fromRow m: [String: Any], record: MachineIdentityRecord) -> MachineCandidate? {
        guard let uid = m["machine_uid"] as? String, !uid.isEmpty else { return nil }
        let caps = m["capabilities"] as? [String: Any]
        func strings(_ any: Any?) -> [String] { (any as? [Any])?.compactMap { $0 as? String } ?? [] }
        var dispatch: MachineHeartbeatBody.Capabilities.Dispatch?
        if let d = caps?["dispatch"] as? [String: Any] {
            dispatch = .init(enabled: jsonBool(d["enabled"]) ?? false, workspaces: strings(d["workspaces"]),
                             kinds: strings(d["kinds"]))
        }
        let label = (m["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? uid
        return MachineCandidate(
            machineUID: uid, label: label, isThisMachine: false, route: .dispatch,
            online: jsonBool(m["online"]) ?? false, alwaysOn: jsonBool(m["always_on"]) ?? false,
            weight: record.weight(for: uid), resources: HostResources.parse(m["resources"]),
            workspaces: strings(caps?["workspaces"]), agentKinds: strings(caps?["agent_kinds"]), dispatch: dispatch,
            lastSeenAt: (m["last_seen_at"] as? String).flatMap(MachinePicker.parseDate))
    }

    /// The candidates for a session in `workspace`: this machine first (so it
    /// wins a tie), then each other machine its gateway lists. `problem` says
    /// why no other machine could be asked (the workspace's gateway can't be
    /// used, or didn't answer); this machine is a candidate either way.
    func candidates(
        workspace: String, config: AppConfig, thisRoute: MachineCandidate.Route
    ) async -> (list: [MachineCandidate], rows: [[String: Any]], destination: Destination?, problem: String?) {
        let here = thisMachine(route: thisRoute, config: config)
        let record = identity.current()
        do {
            let (_, d) = try await destination(forWorkspace: workspace, config: config)
            let rows = try await machines(d)
            let others = rows.compactMap { candidate(fromRow: $0, record: record) }
                .filter { $0.machineUID.lowercased() != here.machineUID.lowercased() }
            return ([here] + others, rows, d, nil)
        } catch {
            return ([here], [], nil, error.localizedDescription)
        }
    }

    // MARK: Picking

    /// What a pick settled on, and how every machine looked.
    struct Resolution {
        var chosen: MachineEvaluation
        var automatic: Bool
        var evaluations: [MachineEvaluation]
    }

    /// Why no machine was picked, with the evaluations for the log.
    struct PickFailure: Error {
        var message: String
        var automatic: Bool
        var evaluations: [MachineEvaluation]
    }

    /// Resolve `host` among `candidates`: `auto` runs the scorer; `local` or
    /// `this` is this machine; anything else is a machine id or label, in any
    /// case. A machine picked by hand must be able to take the session; one
    /// that Automatic only passes over (no sample yet, Manual only) can be,
    /// and so can this machine starting it itself, however busy.
    func resolve(host: String, request: MachinePickRequest, candidates: [MachineCandidate], problem: String?) throws -> Resolution {
        let key = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.lowercased() == "auto" {
            let pick = MachinePicker.pick(candidates, for: request, now: now())
            guard let chosen = pick.chosen else {
                var message = pick.noFitMessage
                if let problem { message += ". Other machines weren't asked: \(problem)" }
                throw PickFailure(message: message, automatic: true, evaluations: pick.evaluations)
            }
            return Resolution(chosen: chosen, automatic: true, evaluations: pick.evaluations)
        }
        let evaluations = candidates.map { MachinePicker.evaluate($0, for: request, now: now()) }
        let match: [MachineEvaluation]
        if ["local", "this"].contains(key.lowercased()) {
            match = evaluations.filter(\.candidate.isThisMachine)
        } else {
            let byID = evaluations.filter { $0.candidate.machineUID.caseInsensitiveCompare(key) == .orderedSame }
            match = byID.isEmpty
                ? evaluations.filter { $0.candidate.label.caseInsensitiveCompare(key) == .orderedSame } : byID
        }
        guard match.count == 1, let chosen = match.first else {
            let message = match.isEmpty
                ? "no machine named \(key) can be reached for this workspace (crow machines list shows them)"
                    + (problem.map { ". Other machines weren't asked: \($0)" } ?? "")
                : "\(match.count) machines are labelled \(key): pass its machine id"
            throw PickFailure(message: message, automatic: false, evaluations: evaluations)
        }
        if let skip = chosen.skip, !chosen.pickable {
            throw PickFailure(message: "\(chosen.candidate.label) can't take it: \(skip.text)",
                              automatic: false, evaluations: evaluations)
        }
        return Resolution(chosen: chosen, automatic: false, evaluations: evaluations)
    }

    /// Log one pick.
    func record(
        via: String, automatic: Bool, request: MachinePickRequest, chosen: MachineCandidate?,
        evaluations: [MachineEvaluation], outcome: String, error: String? = nil, othersUnasked: String? = nil,
        sessionID: String? = nil, runID: String? = nil
    ) {
        log.append(MachinePickLogEntry(
            at: now(), automatic: automatic, via: via, workspace: request.workspace,
            kind: request.mode?.rawValue, agent: request.agent,
            chosen: chosen.map { .init(machineUID: $0.machineUID, label: $0.label, thisMachine: $0.isThisMachine) },
            candidates: evaluations.map(MachinePickLogEntry.Candidate.init), outcome: outcome, error: error,
            othersUnasked: othersUnasked, sessionID: sessionID, runID: runID))
        let what = chosen.map { "\($0.label)\($0.isThisMachine ? " (this machine)" : "")" } ?? "no machine"
        CrowLog.info("[picker] \(automatic ? "automatic" : "manual") pick for \(via) in "
            + "\(request.workspace ?? "?"): \(what), \(outcome)")
    }

    // MARK: JSON

    /// A machine's row in `crow machines list` with the flag on: the row
    /// Corveil returned (``machineRowJSON``) plus the score inputs, and its
    /// score or why it was skipped.
    func rowJSON(_ e: MachineEvaluation, base: [String: JSONValue]) -> JSONValue {
        var row = base
        let c = e.candidate
        let r = c.resources
        row["weight"] = .string(c.weight.rawValue)
        row["weight_value"] = .int(c.weight.value)
        row["always_on"] = .bool(c.alwaysOn)
        row["cores"] = r?.cores.map { .int($0) } ?? .null
        row["cpu"] = r?.cpuUtilization.map { .double(rounded($0)) } ?? .null
        row["free_memory"] = r?.freeMemoryFraction.map { .double(rounded($0)) } ?? .null
        row["memory_total_bytes"] = r?.memoryTotalBytes.map { .int(Int(clamping: $0)) } ?? .null
        row["sampled_at"] = r?.sampledAt.map { .string(MachinePicker.rfc3339($0)) } ?? .null
        row["score"] = e.score.map { .double(rounded($0)) } ?? .null
        row["skip"] = e.skip.map { .string($0.rawValue) } ?? .null
        row["skip_text"] = e.skip.map { .string($0.text) } ?? .null
        row["pickable"] = .bool(e.pickable)
        // `refused_here`: the policy's own words.
        if let refusal = e.candidate.dispatchRefusal { row["refusal"] = .string(refusal) }
        // False for a machine reached through dispatch whose opt-in Corveil
        // doesn't report, whatever skip is shown (no sample goes first).
        row["dispatch_confirmed"] = .bool(!e.dispatchUnconfirmed)
        return .object(row)
    }

    /// `best_unconfirmed`: the machine passed over for its unknown opt-in,
    /// and whether it was scored (`sampled` false: no fresh load sample, so
    /// it might have ranked first).
    static func unconfirmedJSON(_ e: MachineEvaluation) -> JSONValue {
        guard case .object(var o) = hostJSON(e.candidate, automatic: true) else { return .null }
        o["sampled"] = .bool(e.score != nil)
        o["skip"] = e.skip.map { .string($0.rawValue) } ?? .null
        return .object(o)
    }

    /// Why `best` was passed over, for a reply's warning.
    static func unconfirmedPhrase(_ best: MachineEvaluation) -> String {
        best.score != nil
            ? "\(best.candidate.label) ranks best, but Corveil doesn't report whether it takes dispatch"
            : "\(best.candidate.label) may rank best (it sends no fresh load sample: machines.picker off there, "
                + "or an older Crow), and Corveil doesn't report whether it takes dispatch"
    }

    /// The pick as a result's `host`: which machine, and whether Automatic chose it.
    static func hostJSON(_ c: MachineCandidate, automatic: Bool) -> JSONValue {
        .object([
            "machine_uid": .string(c.machineUID), "label": .string(c.label),
            "this_machine": .bool(c.isThisMachine), "automatic": .bool(automatic),
        ])
    }

    private func rounded(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }
}

/// A JSON boolean read with `JSONSerialization`, portably: Linux can't tell
/// an `NSNumber` bool from `1` the way Darwin can, so it goes by the text.
func jsonBool(_ any: Any?) -> Bool? {
    guard let any else { return nil }
    if case .bool(let b) = dispatchJSONValue(any) { return b }
    return nil
}

// MARK: - The handlers

/// `machines-weight-set`, `machines-picks-get`, and `machines-list` with the
/// flag on (crow#1832). `machines-list` itself stays in
/// ``makeMachineDispatchHandlers``, which calls ``machinesListWithScores``.
func makeMachinePickerHandlers(picker: MachineHostPicker) -> [String: CommandRouter.Handler] {
    [
        "machines-weight-set": { params in
            try await mapRPCError {
                guard let raw = params["weight"]?.stringValue, let weight = MachineWeight(argument: raw) else {
                    throw RPCError.invalidParams("weight must be prefer, normal, less or manual")
                }
                guard let machine = params["machine"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !machine.isEmpty else {
                    throw RPCError.invalidParams("machine is required: a machine id or label, or this")
                }
                let record = picker.identity.current()
                let here = MachineIdentity.effectiveLabel(record, defaultLabel: picker.defaultLabel())
                let uid: String
                let label: String
                if ["this", "local"].contains(machine.lowercased()) || machine.caseInsensitiveCompare(here) == .orderedSame
                    || machine.caseInsensitiveCompare(record.machineID) == .orderedSame {
                    (uid, label) = (record.machineID, here)
                } else if UUID(uuidString: machine) != nil {
                    // An id needs no lookup: Settings passes the one it listed.
                    (uid, label) = (machine, machine)
                } else {
                    guard let config = picker.loadConfig(picker.devRoot) else {
                        throw RPCError.applicationError("config.json couldn't be read")
                    }
                    let all = await picker.allRows(config)
                    var found: [String: String] = [:]
                    for (_, m) in all.rows where (m["label"] as? String)?.caseInsensitiveCompare(machine) == .orderedSame {
                        if let id = m["machine_uid"] as? String { found[id.lowercased()] = m["label"] as? String ?? id }
                    }
                    guard found.count == 1, let (id, name) = found.first else {
                        throw RPCError.invalidParams(found.isEmpty
                            ? "no machine labelled \(machine) (crow machines list shows them)"
                            : "\(found.count) machines are labelled \(machine): pass its machine id")
                    }
                    (uid, label) = (id, name)
                }
                let updated = try picker.identity.setWeight(weight, for: uid)
                CrowLog.info("[picker] weight for \(label) set to \(weight.rawValue)")
                return [
                    "machine_uid": .string(uid.lowercased()), "label": .string(label),
                    "weight": .string(weight.rawValue), "weight_value": .int(weight.value),
                    "weights": .object((updated.weights ?? [:]).mapValues { .string($0.rawValue) }),
                ]
            }
        },

        "machines-picks-get": { params in
            try await mapRPCError {
                let days = params["days"]?.intValue ?? 7
                guard (1...365).contains(days) else { throw RPCError.invalidParams("days must be 1–365") }
                let since = picker.now().addingTimeInterval(-Double(days) * 86_400)
                let s = MachinePickSummary.summarize(picker.log.entries(), since: since)
                func share(_ v: Double) -> JSONValue { .double((v * 1000).rounded() / 1000) }
                return [
                    "days": .int(days),
                    "since": .string(MachinePicker.rfc3339(s.since)),
                    "total": .int(s.total), "landed": .int(s.landed),
                    "automatic": .int(s.automatic), "manual": .int(s.manual),
                    "no_fit": .int(s.noFit), "corveil_routed": .int(s.corveilRouted), "failed": .int(s.failed),
                    "others_unasked": .int(s.othersUnasked),
                    "machines": .array(s.machines.map { m in
                        .object([
                            "machine_uid": .string(m.machineUID), "label": .string(m.label),
                            "this_machine": .bool(m.thisMachine), "picks": .int(m.picks),
                            "automatic": .int(m.automatic), "manual": .int(m.manual), "share": share(m.share),
                        ])
                    }),
                    "log": .string(picker.log.url.path),
                ]
            }
        },
    ]
}

/// `sessions: true` on `machines-list`: whether to read each machine's live
/// sessions from Corveil, or nil when it wasn't asked. Read only while this
/// machine shares its own (``FleetPush/isOn(in:)``), and only for every gateway
/// at once: scoring for one workspace has no use for them.
func machinesListSessions(_ params: [String: JSONValue], config: AppConfig) throws -> Bool? {
    switch params["sessions"] {
    case nil, .null?, .bool(false)?: return nil
    case .bool(true)?:
        guard (params["workspace"]?.stringValue ?? "").isEmpty else {
            throw RPCError.invalidParams("sessions doesn't go with workspace")
        }
        return FleetPush.isOn(in: config)
    default: throw RPCError.invalidParams("sessions must be true or false")
    }
}

/// What `machines-list` adds for `sessions: true`: whether they were read, and
/// the gateways that couldn't say.
func machinesListSessionsJSON(_ on: Bool, errors: [JSONValue]) -> [String: JSONValue] {
    [
        "sessions_flag": .object(["key": .string(ExperimentSpec.machinesFleet.key), "on": .bool(on)]),
        "sessions_errors": .array(errors),
    ]
}

/// `machines-list` with `machines.picker` on (crow#1832). With `workspace`,
/// only that workspace's gateway is asked, each machine is scored for a
/// session there (`agent`, `mode`, `has_prompt` and `prompt_bytes` narrow
/// it), and `auto` is the machine Automatic would pick now. Without, every
/// gateway is asked and only load and weight are scored. This machine is
/// always listed, from its own sample, even when no gateway answers.
///
/// `mode` `work`, `explore` or `review` is a session only `crow dispatch` can
/// send, so this machine is scored as dispatch scores it (through its own
/// opt-in, and only if Corveil lists it), and `auto` is what `crow dispatch
/// --host auto` would do: a machine, or `auto_routing: corveil` when it would
/// leave the run to Corveil. `manager` or none scores this machine as a
/// Manager started here. `route` overrides that: `local` scores this machine
/// as starting the session itself whatever the mode, as the new-session
/// draft's Host does for `spawn-child --host` (crow#1941), and `dispatch` as
/// dispatch would reach it. `ticketless: true` scores a ticketless work
/// session, which Automatic never sends to a machine reached through dispatch
/// (`ticketless_unconfirmed`). `best_unconfirmed` names a machine that would
/// have ranked best but was passed over because Corveil doesn't report its
/// dispatch opt-in.
func machinesListWithScores(
    picker: MachineHostPicker, params: [String: JSONValue], config: AppConfig
) async throws -> [String: JSONValue] {
    let me = picker.identity.current().machineID.lowercased()
    let record = picker.identity.current()
    let workspace = (params["workspace"]?.stringValue?.trimmingCharacters(in: .whitespaces))
        .flatMap { $0.isEmpty ? nil : $0 }
    let agent = (params["agent"]?.stringValue).flatMap { $0.isEmpty ? nil : $0 }
    var mode: MachineDispatchMode?
    if let raw = params["mode"]?.stringValue, !raw.isEmpty {
        guard let m = MachineDispatchMode(rawValue: raw.lowercased()) else {
            throw RPCError.invalidParams("mode must be work, explore, review or manager")
        }
        mode = m
    }
    var promptBytes: Int?
    if let value = params["prompt_bytes"], value != .null {
        guard let n = value.intValue, n >= 0 else {
            throw RPCError.invalidParams("prompt_bytes must be a whole number of bytes")
        }
        promptBytes = n
    }
    var route: MachineCandidate.Route?
    if let raw = params["route"]?.stringValue, !raw.isEmpty {
        guard let r = MachineCandidate.Route(rawValue: raw.lowercased()) else {
            throw RPCError.invalidParams("route must be local or dispatch")
        }
        route = r
    }
    let request = MachinePickRequest(
        workspace: workspace, agent: agent, mode: mode, hasPrompt: params["has_prompt"]?.boolValue ?? true,
        promptBytes: promptBytes, ticketless: params["ticketless"]?.boolValue ?? false)
    let viaDispatch = route.map { $0 == .dispatch } ?? (mode != nil && mode != .manager)
    var here = picker.thisMachine(route: viaDispatch ? .dispatch : .local, config: config)
    // Of what this machine's own policy checks on arrival, the listing is
    // told only the agent (`crow dispatch` asks the policy about the whole
    // run).
    if viaDispatch, let agent, let mode, let settings = record.dispatch {
        here.dispatchRefusal = MachineDispatchPolicy.agentRefusal(
            agent, mode: mode, ticketless: request.ticketless, settings: settings, config: config)
    }
    let now = picker.now()
    let sessions = try machinesListSessions(params, config: config)
    var sessionErrors: [JSONValue] = []

    var rows: [(baseURL: String?, machine: [String: Any])] = []
    var errors: [JSONValue] = []
    var warning: String?
    if let workspace {
        let found = await picker.candidates(workspace: workspace, config: config, thisRoute: here.route)
        let base = found.destination?.baseURL
        rows = found.rows.map { (machine: [String: Any]) -> (baseURL: String?, machine: [String: Any]) in
            (base, machine)
        }
        if let problem = found.problem {
            let base: JSONValue = found.destination.map { JSONValue.string($0.baseURL) } ?? .null
            errors.append(.object(["base_url": base, "error": .string(problem)]))
        }
    } else {
        let all = await picker.allRows(config, sessions: sessions == true)
        rows = all.rows.map { ($0.baseURL, $0.machine) }
        sessionErrors = all.sessionErrors
        errors = all.errors
        if all.asked == 0 {
            warning = all.unresolved
                ? "a workspace's Corveil key is an op:// reference that didn't resolve, so only this machine is listed"
                : "no workspace uploads session logs to a Corveil gateway, so only this machine is listed"
        } else if all.unresolved {
            warning = "a workspace's Corveil key is an op:// reference that didn't resolve, "
                + "so the machines on its gateway aren't listed"
        }
    }

    // The candidates Automatic chooses among: for dispatch, exactly the ones
    // `dispatch-send` builds from these rows; for a Manager, this machine
    // first, then every other machine listed.
    let candidates: [MachineCandidate]
    if viaDispatch {
        candidates = dispatchCandidates(picker: picker, rows: rows.map(\.machine), config: config, here: here)
    } else {
        candidates = [here] + rows.compactMap { (_, m) -> MachineCandidate? in
            (m["machine_uid"] as? String)?.lowercased() == me ? nil : picker.candidate(fromRow: m, record: record)
        }
    }
    let thisCandidate = candidates.first(where: \.isThisMachine) ?? here

    var listed: [JSONValue] = []
    var sawThis = false
    for (baseURL, m) in rows {
        let base = machineRowJSON(m, baseURL: baseURL ?? "", thisMachineID: me)
        guard case .object(var fields) = base else { continue }
        if baseURL == nil { fields["base_url"] = .null }
        let isThis = (m["machine_uid"] as? String)?.lowercased() == me
        guard let candidate = isThis ? thisCandidate : picker.candidate(fromRow: m, record: record) else { continue }
        if isThis { sawThis = true }
        listed.append(picker.rowJSON(MachinePicker.evaluate(candidate, for: request, now: now), base: fields))
    }
    if !sawThis {
        // Not registered yet (machines.identity off, or no heartbeat answered):
        // listed from what this machine knows about itself. Dispatch can't
        // reach a machine Corveil doesn't list, so for dispatch it is offline.
        var unlisted = here
        if viaDispatch { unlisted.online = false }
        let fields: [String: JSONValue] = [
            "machine_uid": .string(here.machineUID), "label": .string(here.label), "online": .bool(true),
            "this_machine": .bool(true), "registered": .bool(false), "base_url": .null,
            "workspaces": .array(here.workspaces.map(JSONValue.string)),
            "agent_kinds": .array(here.agentKinds.map(JSONValue.string)),
        ]
        listed.insert(picker.rowJSON(MachinePicker.evaluate(unlisted, for: request, now: now), base: fields), at: 0)
    }
    var out: [String: JSONValue] = [
        "machines": .array(listed), "errors": .array(errors),
        "flag": .object(["key": .string(ExperimentSpec.machinesPicker.key), "on": .bool(true)]),
    ]
    if workspace != nil {
        let pick = MachinePicker.pick(candidates, for: request, now: now)
        if let best = pick.unconfirmedBest {
            out["best_unconfirmed"] = MachineHostPicker.unconfirmedJSON(best)
        }
        if viaDispatch, pick.leftToCorveil {
            out["auto"] = .null
            out["auto_routing"] = .string("corveil")
        } else {
            out["auto"] = pick.chosen.map { MachineHostPicker.hostJSON($0.candidate, automatic: true) } ?? .null
            if pick.chosen == nil { out["auto_error"] = .string(pick.noFitMessage) }
        }
    }
    if let warning { out["warning"] = .string(warning) }
    if let sessions { out.merge(machinesListSessionsJSON(sessions, errors: sessionErrors)) { $1 } }
    return out
}

/// `create-manager` with `host` (crow#1832): start the Manager on the machine
/// `host` names, or the one Automatic picks. Without `host`, `original` as
/// before. This machine starts it through `original`; another machine gets
/// it through Corveil dispatch, pinned to it, with the prompt as its brief.
///
/// `host` is never taken over MCP: a dispatched run (and an MCP client)
/// starts its Manager here. A remote browser is refused before this runs
/// (`RPCWebSocketHandler.localOnlyDenial`): sending spends the Corveil key.
func makeCreateManagerHostRoute(
    original: @escaping CommandRouter.Handler,
    picker: MachineHostPicker,
    workspaceContext: @escaping @Sendable (String?) async -> String?
) -> CommandRouter.Handler {
    { params in
        guard let hostValue = params["host"], hostValue != .null else { return try await original(params) }
        return try await mapRPCError {
            guard let raw = hostValue.stringValue else { throw RPCError.invalidParams("host must be a string") }
            let host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            var rest = params
            rest["host"] = nil
            if host.isEmpty { return try await original(rest) }
            if try daemonMCPOrigin(params) != nil {
                throw RPCError.invalidParams("host isn't accepted over MCP: the Manager starts on this machine")
            }
            guard let config = picker.loadConfig(picker.devRoot) else {
                throw RPCError.applicationError("config.json couldn't be read")
            }
            guard picker.isOn(config) else {
                throw RPCError.invalidParams(
                    "host needs the machines.picker trial: crow flag on machines.picker (or leave --host out)")
            }
            // The workspace and prompt as `create-manager` reads them.
            let requested = (params["workspace"]?.stringValue).flatMap { $0.isEmpty ? nil : $0 }
            let context = await workspaceContext(params["from_session"]?.stringValue)
            let tag = try ManagerWorkspaceTag.resolve(requested: requested, context: context, config: config)
            let prompt: String?
            do {
                prompt = try ManagerCreation.validatedPrompt(params["prompt"]?.stringValue)
            } catch let error as ManagerCreation.InvalidRequest {
                throw RPCError.invalidParams(error.description)
            }
            // As another machine would get it. This machine gets it as typed.
            let sendable = prompt.map(MachineHostPicker.dispatchPrompt)
            let agent = (params["agent_kind"]?.stringValue).flatMap { $0.isEmpty ? nil : $0 }
            try refuseOptionsElsewhere(
                params, keys: ["model", "effort", "permission_mode", StartAttachments.paramKey], host: host)
            let request = MachinePickRequest(
                workspace: tag.workspaceName, agent: agent, mode: .manager, hasPrompt: prompt != nil,
                promptBytes: sendable?.utf8.count)
            // This machine by hand needs nothing from the gateway: no answer
            // could change the choice, and a silent one would hold up a start
            // here. The pick log then lists only this machine.
            let found: (list: [MachineCandidate], destination: DispatchDestination?, problem: String?)
            if ["this", "local"].contains(host.lowercased()) {
                found = ([picker.thisMachine(route: .local, config: config)], nil, nil)
            } else {
                let all = await picker.candidates(workspace: tag.workspaceName, config: config, thisRoute: .local)
                found = (all.list, all.destination, all.problem)
            }

            let resolution: MachineHostPicker.Resolution
            do {
                resolution = try picker.resolve(
                    host: host, request: request, candidates: found.list, problem: found.problem)
            } catch let failure as MachineHostPicker.PickFailure {
                picker.record(via: "create-manager", automatic: failure.automatic, request: request, chosen: nil,
                              evaluations: failure.evaluations, outcome: "no_fit", error: failure.message,
                              othersUnasked: found.problem)
                throw RPCError.applicationError(failure.message)
            }
            let chosen = resolution.chosen.candidate
            func record(_ outcome: String, error: String? = nil, sessionID: String? = nil, runID: String? = nil) {
                picker.record(via: "create-manager", automatic: resolution.automatic, request: request,
                              chosen: chosen, evaluations: resolution.evaluations, outcome: outcome, error: error,
                              othersUnasked: found.problem, sessionID: sessionID, runID: runID)
            }
            // Automatic chose among this machine alone: say so, or a locked
            // key or a gateway outage reads as "no other machines".
            let unasked = resolution.automatic
                ? found.problem.map { "Other machines weren't asked, so Automatic chose among this one alone: \($0)" }
                : nil

            if chosen.route == .local {
                do {
                    var result = try await original(rest)
                    record("started", sessionID: result["session_id"]?.stringValue)
                    result["host"] = MachineHostPicker.hostJSON(chosen, automatic: resolution.automatic)
                    if let unasked {
                        result["warning"] = .string(
                            [result["warning"]?.stringValue, unasked].compactMap { $0 }.joined(separator: ". "))
                    }
                    return result
                } catch {
                    record("failed", error: error.localizedDescription)
                    throw error
                }
            }

            // Another machine: through dispatch, pinned to it, on the
            // workspace's own gateway. The candidate came from that gateway,
            // so it exists.
            guard let d = found.destination else {
                throw RPCError.applicationError("workspace \(tag.workspaceName)'s Corveil gateway can't be used")
            }
            // Its dispatch policy refuses what `promptProblem` refuses: say so
            // now, rather than queue a run that can only be refused there.
            if let sendable, let problem = MCPSpawnGuard.promptProblem(sendable) {
                let text = "\(chosen.label) would refuse it: \(problem)"
                record("failed", error: text)
                throw RPCError.invalidParams(text)
            }
            let body = CorveilDispatchAPI.EnqueueBody(
                workspace: tag.workspaceName, mode: MachineDispatchMode.manager.rawValue, prompt: sendable,
                agent: agent, target: chosen.machineUID)
            var out = try await picker.enqueue(
                body, on: d,
                mayBeQueued: "the Manager may still be queued for \(chosen.label): check \(chosen.label)'s sidebar "
                    + "before you create another",
                record: { record($0, error: $1, runID: $2) })
            let runID = out["run_id"]?.stringValue
            CrowLog.info("[dispatch] queued run \(runID ?? "?") for \(chosen.machineUID): manager in workspace "
                + "\(tag.workspaceName) (picked \(resolution.automatic ? "automatically" : "by hand"))")
            out["dispatched"] = .bool(true)
            out["base_url"] = .string(d.baseURL)
            out["workspace_name"] = .string(tag.workspaceName)
            out["host"] = MachineHostPicker.hostJSON(chosen, automatic: resolution.automatic)
            var warnings: [String] = []
            if resolution.chosen.dispatchUnconfirmed {
                // Only by hand: Automatic passes such a machine over.
                warnings.append("Corveil doesn't say whether \(chosen.label) takes dispatch: if machines.dispatch "
                    + "is off there, nothing starts and the run expires unclaimed"
                    + (runID.map { " (crow dispatch-status \($0) shows whether it was taken)" } ?? ""))
            }
            let dropped = ["name", "runtime"].filter { params[$0] != nil && params[$0] != .null }
            if !dropped.isEmpty {
                warnings.append("\(chosen.label) names and runs the Manager by its own defaults: "
                    + dropped.joined(separator: " and ") + " weren't sent")
            }
            if !warnings.isEmpty { out["warning"] = .string(warnings.joined(separator: ". ")) }
            return out
        }
    }
}

/// `spawn-child` with `host` (crow#1941): start a ticketless session with no
/// parent (New's Host select, `crow spawn-child --host`) on
/// the machine `host` names, or the one Automatic picks. Without `host`,
/// `original` as before. This machine starts it through `original`; another
/// machine gets a ticketless `work` run through Corveil dispatch, pinned to
/// it, with the workspace, the repo as `owner/repo` and the task as its
/// prompt, which it starts with its own `spawn-child` (`DispatchPlan`).
///
/// The receiving machine refuses such a run unless the SDK runtime is on for
/// work sessions there, the repo is tracked by the workspace there, and its
/// folder there holds a clone of it (`MachineDispatchPolicy.ticketlessRepo`),
/// and it advertises none of them. So Automatic keeps a ticketless session on
/// this machine (it asks the gateway nothing), and a machine picked by hand
/// gets it with a warning saying what it needs
/// (`MachinePickRequest.ticketless`).
///
/// `host` is refused with a parent (a child lives with its parent's
/// worktrees), with `pr_url`, and over MCP. A remote browser is refused before
/// this runs (`RPCWebSocketHandler.localOnlyDenial`): sending spends the
/// Corveil key.
///
/// `repoSlug` reads a repo's `owner/repo` from its clone in the workspace's
/// folder (``spawnChildRepoSlug(devRoot:workspace:repo:)``); tests inject it.
func makeSpawnChildHostRoute(
    original: @escaping CommandRouter.Handler,
    picker: MachineHostPicker,
    repoSlug: (@Sendable (_ workspace: String, _ repo: String) -> String?)? = nil
) -> CommandRouter.Handler {
    let devRoot = picker.devRoot
    let slugOf = repoSlug ?? { workspace, repo in
        spawnChildRepoSlug(devRoot: devRoot, workspace: workspace, repo: repo)
    }
    return { params in
        guard let hostValue = params["host"], hostValue != .null else { return try await original(params) }
        return try await mapRPCError {
            guard let raw = hostValue.stringValue else { throw RPCError.invalidParams("host must be a string") }
            let host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            var rest = params
            rest["host"] = nil
            if host.isEmpty { return try await original(rest) }
            if try daemonMCPOrigin(params) != nil {
                throw RPCError.invalidParams("host isn't accepted over MCP: the session starts on this machine")
            }
            func text(_ key: String) -> String? {
                (params[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            }
            if text("parent_session_id") != nil {
                throw RPCError.invalidParams(
                    "host is for a session with no parent: a child session starts beside its parent, on this machine")
            }
            if text("pr_url") != nil {
                throw RPCError.invalidParams("host goes with task and repo: a session for an open PR starts on this machine")
            }
            guard let task = text("task"), let repo = text("repo") else {
                throw RPCError.invalidParams("host needs task and repo: the session's first message and the repo it works in")
            }
            guard let workspaceRef = text("workspace") else {
                throw RPCError.invalidParams(
                    "host needs workspace: the workspace the session opens in, whose Corveil gateway sends it elsewhere")
            }
            guard let config = picker.loadConfig(picker.devRoot) else {
                throw RPCError.applicationError("config.json couldn't be read")
            }
            guard picker.isOn(config) else {
                throw RPCError.invalidParams(
                    "host needs the machines.picker trial: crow flag on machines.picker (or leave --host out)")
            }
            // `auto` never sends a session with no ticket elsewhere.
            if host.lowercased() != "auto" {
                try refuseOptionsElsewhere(
                    params, keys: AgentStartChoice.paramKeys + [StartAttachments.paramKey], host: host)
            }
            // As `spawn-child` resolves it: an id, or a name in any case.
            let byName = config.workspaces.filter { $0.name.caseInsensitiveCompare(workspaceRef) == .orderedSame }
            guard let workspace = UUID(uuidString: workspaceRef).flatMap({ id in config.workspaces.first { $0.id == id } })
                ?? (byName.count == 1 ? byName.first : nil) else {
                throw RPCError.invalidParams(byName.isEmpty
                    ? "no workspace named \(workspaceRef) is configured on this machine"
                    : "\(workspaceRef) matches \(byName.count) workspaces; pass its id")
            }
            // As another machine would get it. This machine gets it as typed.
            let sendable = MachineHostPicker.dispatchPrompt(task)
            let request = MachinePickRequest(
                workspace: workspace.name, agent: AgentKind.claudeCode.rawValue, mode: .work, hasPrompt: true,
                promptBytes: sendable.utf8.count, ticketless: true)
            // This machine by hand needs nothing from the gateway, and nor
            // does Automatic: it never sends a ticketless session elsewhere,
            // so no answer could change its choice, and a silent gateway
            // would hold up a start here. The pick log then lists this
            // machine alone.
            let automatic = host.lowercased() == "auto"
            let found: (list: [MachineCandidate], destination: DispatchDestination?, problem: String?)
            if automatic || ["this", "local"].contains(host.lowercased()) {
                found = ([picker.thisMachine(route: .local, config: config)], nil, nil)
            } else {
                let all = await picker.candidates(workspace: workspace.name, config: config, thisRoute: .local)
                found = (all.list, all.destination, all.problem)
            }

            let resolution: MachineHostPicker.Resolution
            do {
                resolution = try picker.resolve(
                    host: host, request: request, candidates: found.list, problem: found.problem)
            } catch var failure as MachineHostPicker.PickFailure {
                if failure.automatic {
                    failure.message += ". Automatic doesn't send a ticketless session to another machine: "
                        + "pick one by hand (crow spawn-child --host <machine>)"
                }
                picker.record(via: "spawn-child", automatic: failure.automatic, request: request, chosen: nil,
                              evaluations: failure.evaluations, outcome: "no_fit", error: failure.message,
                              othersUnasked: found.problem)
                throw RPCError.applicationError(failure.message)
            }
            let chosen = resolution.chosen.candidate
            func record(_ outcome: String, error: String? = nil, sessionID: String? = nil, runID: String? = nil) {
                picker.record(via: "spawn-child", automatic: resolution.automatic, request: request,
                              chosen: chosen, evaluations: resolution.evaluations, outcome: outcome, error: error,
                              othersUnasked: found.problem, sessionID: sessionID, runID: runID)
            }

            if chosen.route == .local {
                do {
                    var result = try await original(rest)
                    record("started", sessionID: result["session_id"]?.stringValue)
                    result["host"] = MachineHostPicker.hostJSON(chosen, automatic: resolution.automatic)
                    return result
                } catch {
                    record("failed", error: error.localizedDescription)
                    throw error
                }
            }

            // Another machine: through dispatch, pinned to it, on the
            // workspace's own gateway. The candidate came from that gateway,
            // so it exists.
            guard let d = found.destination else {
                throw RPCError.applicationError("workspace \(workspace.name)'s Corveil gateway can't be used")
            }
            // The run names its repo as `owner/repo`; the draft names it by
            // its folder here.
            let slug: String
            if repo.contains("/") {
                let parts = repo.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard parts.count >= 2, parts.allSatisfy(MachineDispatchPolicy.isSlugPart) else {
                    let text = "repo must be a folder name such as crow, or owner/repo, not \(repo)"
                    record("failed", error: text)
                    throw RPCError.invalidParams(text)
                }
                slug = repo
            } else if let found = slugOf(workspace.name, repo) {
                slug = found
            } else {
                let text = "Crow can't tell \(repo)'s owner/repo from workspace \(workspace.name)'s folder here (no "
                    + "clone of that name, or its origin can't be read), so \(chosen.label) can't be told which repo "
                    + "it is: name the repo as owner/repo"
                record("failed", error: text)
                throw RPCError.invalidParams(text)
            }
            // Its dispatch policy refuses what `promptProblem` refuses: say so
            // now, rather than queue a run that can only be refused there.
            if let problem = MCPSpawnGuard.promptProblem(sendable) {
                let text = "\(chosen.label) would refuse it: \(problem)"
                record("failed", error: text)
                throw RPCError.invalidParams(text)
            }
            let body = CorveilDispatchAPI.EnqueueBody(
                workspace: workspace.name, mode: MachineDispatchMode.work.rawValue, prompt: sendable, repo: slug,
                target: chosen.machineUID)
            var out = try await picker.enqueue(
                body, on: d,
                mayBeQueued: "the session may still be queued for \(chosen.label): check \(chosen.label)'s sidebar "
                    + "before you start it again",
                record: { record($0, error: $1, runID: $2) })
            let runID = out["run_id"]?.stringValue
            CrowLog.info("[dispatch] queued run \(runID ?? "?") for \(chosen.machineUID): ticketless work on \(slug) "
                + "in workspace \(workspace.name) (picked by hand)")
            out["dispatched"] = .bool(true)
            out["base_url"] = .string(d.baseURL)
            out["workspace_name"] = .string(workspace.name)
            out["repo"] = .string(slug)
            out["host"] = MachineHostPicker.hostJSON(chosen, automatic: resolution.automatic)
            // Only by hand gets here, so each is a check it can't see.
            var warnings = [
                "\(chosen.label) starts it only with the SDK runtime for work "
                    + "sessions on there, \(slug) tracked by workspace \(workspace.name), and a clone of it in that "
                    + "workspace's folder there: Crow can't see those from here, so if one is missing the run is "
                    + "refused there",
            ]
            if resolution.chosen.dispatchUnconfirmed {
                warnings.append("Corveil doesn't say whether \(chosen.label) takes dispatch: if machines.dispatch "
                    + "is off there, nothing starts and the run expires unclaimed")
            }
            let dropped = ["name", "base_branch"].filter { text($0) != nil }
            if !dropped.isEmpty {
                warnings.append("\(chosen.label) names and branches the session by its own defaults: "
                    + dropped.joined(separator: " and ") + " weren't sent")
            }
            if let runID { warnings.append("crow dispatch-status \(runID) shows whether it was taken") }
            out["warning"] = .string(warnings.joined(separator: ". "))
            return out
        }
    }
}

/// The `owner/repo` of the clone `spawn-child` would take for `repo` in
/// `workspace`'s folder (crow#1941), read from its `origin`: the clone in a
/// folder of that name, as ``ChildSpawnRunner`` finds it. Nil when there is
/// none, or its origin can't be read.
func spawnChildRepoSlug(devRoot: String, workspace: String, repo: String) -> String? {
    let folder = (repo as NSString).lastPathComponent.lowercased()
    let clone = StartWorkCloneScan.scan("\(devRoot)/\(workspace)").first { clone in
        if case .unreadable = clone.found { return false }
        return clone.name.lowercased() == folder
    }
    return clone?.remote?.slug
}

/// Another machine starts a session by its own defaults: a dispatch run carries
/// no agent options (crow#1988). So they are refused with any `host` but this
/// machine, rather than dropped. `auto` counts as another where it may pick one.
func refuseOptionsElsewhere(_ params: [String: JSONValue], keys: [String], host: String) throws {
    guard !["this", "local"].contains(host.lowercased()),
          let key = keys.first(where: { params[$0].map { $0 != .null } ?? false }) else { return }
    if key == StartAttachments.paramKey {
        throw RPCError.invalidParams(
            "attachments can't go with host \(host): the files are on this machine. "
                + "Leave them out, or start it on this machine.")
    }
    throw RPCError.invalidParams(
        "\(key) can't go with host \(host): another machine starts it with its own agent, model, effort and mode. "
            + "Leave it out, or start it on this machine.")
}
