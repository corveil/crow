import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// The Crow build on each of the operator's machines, and how far behind
/// `main` it is (ADR 0058).
///
/// A machine is known from its own answer on Tailscale (ADR 0055), from its
/// heartbeat in Corveil, or both. Each source fails by itself: one that can't
/// be read is listed in `errors` and hides nothing the other found. It sends
/// no machine anything it isn't sent already.
actor MachineBuildsService {
    static let listVersion = 1
    static let interval: TimeInterval = 3600
    /// How long an answer is given again, so open browsers don't each ask.
    static let keep: TimeInterval = 300
    /// A machine this far behind in time is worth a word: `main` moves daily,
    /// so nearly every build is some commits behind.
    static let staleAfter: TimeInterval = 7 * 24 * 3600

    struct Machine: Sendable, Equatable {
        var id: String
        var label: String
        /// `<version>+<short sha>`, as machines send it.
        var build: String?
        var online: Bool
        var lastSeenAt: String?
        var sources: [String]
        var isThis = false
    }

    struct Found: Sendable {
        var machines: [Machine] = []
        /// Machines on the tailnet whose build can't be read: node and why.
        var unknown: [(node: String, online: Bool, reason: String)] = []
        var errors: [String] = []
    }

    private let build: BuildInfo
    private let this: @Sendable () -> (id: String, label: String)
    private let tailnet: @Sendable (_ refresh: Bool) async -> [String: JSONValue]?
    private let corveil: @Sendable (_ refresh: Bool) async -> (rows: [[String: JSONValue]], errors: [String])
    private let compare: @Sendable (_ builds: [BuildInfo], _ force: Bool) async -> [VersionUpdateStatus]
    private let enabled: @Sendable () -> Bool
    private let now: @Sendable () -> Date

    private var answer: [String: JSONValue]?
    private var answeredAt = Date.distantPast
    private var stale: [JSONValue] = []
    private var reading: Task<[String: JSONValue], Never>?

    init(
        build: BuildInfo,
        this: @escaping @Sendable () -> (id: String, label: String),
        tailnet: @escaping @Sendable (_ refresh: Bool) async -> [String: JSONValue]?,
        corveil: @escaping @Sendable (_ refresh: Bool) async -> (rows: [[String: JSONValue]], errors: [String]),
        compare: @escaping @Sendable (_ builds: [BuildInfo], _ force: Bool) async -> [VersionUpdateStatus],
        enabled: @escaping @Sendable () -> Bool,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.build = build
        self.this = this
        self.tailnet = tailnet
        self.corveil = corveil
        self.compare = compare
        self.enabled = enabled
        self.now = now
    }

    /// Looks once an hour while the version check is on, so a stale machine is
    /// noticed with Settings closed.
    nonisolated func start(after delay: TimeInterval = 90, changed: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        Task {
            try? await Task.sleep(for: .seconds(delay))
            while !Task.isCancelled {
                if self.enabled() {
                    let before = await self.stale
                    _ = await self.list()
                    if await self.stale != before { await changed() }
                }
                try? await Task.sleep(for: .seconds(Self.interval))
            }
        }
    }

    /// The machines the last look found far behind, without looking again.
    func staleMachines() -> JSONValue { .array(stale) }

    func list(refresh: Bool = false) async -> [String: JSONValue] {
        if let reading { return await reading.value }
        if !refresh, let answer, now().timeIntervalSince(answeredAt) < Self.keep { return answer }
        let task = Task { await read(refresh: refresh) }
        reading = task
        let result = await task.value
        reading = nil
        return result
    }

    private func read(refresh: Bool) async -> [String: JSONValue] {
        async let peers = tailnet(refresh)
        async let registered = corveil(refresh)
        let found = Self.merge(this: this(), build: build, peers: await peers, registered: await registered)
        let known = found.machines.compactMap { machine in
            machine.isThis ? build : machine.build.flatMap(Self.parse)
        }
        var statuses: [String: VersionUpdateStatus] = [:]
        if enabled() || refresh {
            let distinct = Dictionary(known.map { ($0.gitSha, $0) }, uniquingKeysWith: { first, _ in first }).values
            for status in await compare(distinct.sorted { $0.gitSha < $1.gitSha }, refresh) { statuses[status.localSha] = status }
        }
        var rows: [JSONValue] = [], behind: [JSONValue] = []
        for machine in found.machines {
            let info = machine.isThis ? build : machine.build.flatMap(Self.parse)
            let row = self.row(machine, info, info.flatMap { statuses[$0.gitSha] })
            rows.append(.object(row))
            if !machine.isThis, row["stale"] == .bool(true) { behind.append(.object(row)) }
        }
        stale = behind
        let result: [String: JSONValue] = [
            "version": .int(Self.listVersion),
            "machines": .array(rows),
            "unknown": .array(found.unknown.map {
                .object(["node": .string($0.node), "online": .bool($0.online), "reason": .string($0.reason)])
            }),
            "errors": .array(found.errors.map(JSONValue.string)),
            "checked_at": .string(machineISOString(now())),
        ]
        answer = result
        answeredAt = now()
        return result
    }

    private func row(_ machine: Machine, _ info: BuildInfo?, _ status: VersionUpdateStatus?) -> [String: JSONValue] {
        func text(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
        var reason = status?.reason
        if info == nil { reason = "This machine didn't say which build it runs." } else if status == nil {
            reason = "Not compared: the version check is off."
        }
        var isStale = false
        if status?.state == .behind, let date = status?.localDate.flatMap(Self.day) {
            isStale = now().timeIntervalSince(date) > Self.staleAfter
        }
        return [
            "machine_id": .string(machine.id), "label": .string(machine.label), "this_machine": .bool(machine.isThis),
            "online": .bool(machine.online), "last_seen_at": text(machine.lastSeenAt),
            "sources": .array(machine.sources.map(JSONValue.string)),
            "version": text(info?.version), "sha": text(info?.gitSha), "commit_date": text(status?.localDate),
            "state": .string(status?.state.rawValue ?? "unknown"),
            "behind_by": status?.state == .behind ? (status?.behindBy.map(JSONValue.int) ?? .null) : .null,
            "stale": .bool(isStale), "compare_url": text(status?.compareUrl), "reason": text(reason),
        ]
    }

    // MARK: - Putting the sources together

    static func merge(
        this: (id: String, label: String), build: BuildInfo, peers: [String: JSONValue]?,
        registered: (rows: [[String: JSONValue]], errors: [String])
    ) -> Found {
        var found = Found(errors: registered.errors)
        var byID: [String: Machine] = [:]
        // Another machine's answers: text from outside, so bounded.
        func text(_ value: JSONValue?) -> String? {
            value?.stringValue.map { String($0.prefix(100)) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        for row in registered.rows {
            guard let id = text(row["machine_uid"])?.lowercased() else { continue }
            // One machine can be registered with two gateways: the newest beat counts.
            let machine = Machine(
                id: id, label: text(row["label"]) ?? id, build: text(row["crow_version"]), online: row["online"]?.boolValue ?? false,
                lastSeenAt: text(row["last_seen_at"]), sources: ["corveil"])
            if let old = byID[id], (old.lastSeenAt ?? "") >= (machine.lastSeenAt ?? "") { continue }
            byID[id] = machine
        }
        if let error = text(peers?["tailscale"]?.objectValue?["error"]) { found.errors.append("Tailscale: \(error)") }
        for peer in peers?["peers"]?.arrayValue ?? [] {
            guard let peer = peer.objectValue, let id = text(peer["machine_id"])?.lowercased() else { continue }
            let reachable = peer["reachable"]?.boolValue ?? false
            var machine = byID[id] ?? Machine(id: id, label: id, build: nil, online: false, lastSeenAt: nil, sources: [])
            // It answered itself just now. An old answer doesn't beat a heartbeat.
            if reachable || machine.build == nil {
                machine.build = text(peer["build"])
                machine.label = text(peer["label"]) ?? machine.label
                machine.lastSeenAt = text(peer["last_ok_at"]) ?? machine.lastSeenAt
            }
            machine.online = machine.online || reachable
            machine.sources.append("tailscale")
            byID[id] = machine
        }
        let me = this.id.lowercased()
        let mine = Machine(
            id: me, label: this.label, build: nil, online: true, lastSeenAt: nil,
            sources: ["this"] + (byID[me]?.sources ?? []), isThis: true)
        byID[me] = nil
        found.machines = [mine] + byID.values.sorted { ($0.label.lowercased(), $0.id) < ($1.label.lowercased(), $1.id) }
        for other in peers?["others"]?.arrayValue ?? [] {
            guard let other = other.objectValue, let node = text(other["node"]), let reason = text(other["reason"]),
                  reason != "this_machine_id" else { continue }
            found.unknown.append((node, other["online"]?.boolValue ?? false, reason))
        }
        return found
    }

    /// `<version>+<short sha>` back into its parts.
    static func parse(_ value: String) -> BuildInfo? {
        guard let plus = value.lastIndex(of: "+") else { return nil }
        let sha = String(value[value.index(after: plus)...])
        guard sha.range(of: "^[0-9a-f]{7,40}$", options: .regularExpression) != nil else { return nil }
        return BuildInfo(version: String(value[..<plus]), gitSha: sha, buildDate: "")
    }

    private static func day(_ text: String) -> Date? {
        try? Date("\(text)T00:00:00Z", strategy: .iso8601)
    }
}

extension MachineBuildsService {
    static func live(
        build: BuildInfo, devRoot: String, peers: TailnetPeerService, versions: VersionUpdateService
    ) -> MachineBuildsService {
        // The same keys and requests as `crow machines list`.
        let picker = MachineHostPicker(devRoot: devRoot, sampler: nil)
        return MachineBuildsService(
            build: build,
            this: {
                let record = MachineIdentityStore.shared.current()
                return (record.machineID, MachineIdentity.effectiveLabel(record, defaultLabel: MachineHost.shortHostName()))
            },
            tailnet: { refresh in
                if refresh { await peers.refresh() }
                return await peers.snapshot()
            },
            corveil: { refresh in
                // With `machines.identity` off, Corveil is asked only when a
                // person asks, as `crow machines list` does.
                guard let config = ConfigStore.loadConfig(devRoot: devRoot),
                      refresh || ExperimentFlags.isOn(.machinesIdentity, in: config) else { return ([], []) }
                let all = await picker.allRows(config)
                let rows = all.rows.compactMap { row -> [String: JSONValue]? in
                    machineRowJSON(row.machine, baseURL: row.baseURL, thisMachineID: "").objectValue
                }
                var errors = all.errors.compactMap { error -> String? in
                    guard let error = error.objectValue, let url = error["base_url"]?.stringValue else { return nil }
                    return "\(url): \(error["error"]?.stringValue ?? "no answer")"
                }
                if all.unresolved { errors.append("A workspace's Corveil key couldn't be read.") }
                return (rows, errors)
            },
            compare: { await versions.statuses(of: $0, force: $1) },
            enabled: { ConfigStore.loadConfig(devRoot: devRoot)?.versionUpdate.enabled ?? VersionUpdateConfig().enabled })
    }
}
