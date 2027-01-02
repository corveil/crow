import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// Finds the operator's other Crows on Tailscale (ADR 0055), while the
/// `machines.tailnet` trial flag is on.
///
/// Every minute it reads `tailscale status`, asks the operator's online Macs
/// and Linux machines for their ``CrowPeerDescriptor``, and keeps who answered.
/// A machine that isn't a Crow is asked again every ten minutes, or when it
/// comes back online. Phones, Windows machines and other people's machines
/// aren't asked.
///
/// - **Nothing secret is sent.** Each question is a plain `GET` (``PeerProbe``).
///   Code that later sends a credential to a peer gets the address from
///   ``verifiedAddress(of:)``, which asks again first.
/// - **The list is in memory.** It is a minute old at most, and the first pass
///   after a start fills it. With the flag off it is dropped.
/// - **Records are kept by Tailscale's id for the machine,** not its name or
///   address, so a new machine that takes an old one's name starts unknown.
actor TailnetPeerService {
    /// The shape of ``snapshot()``. Raised only for a change a reader of the
    /// old shape would misread; a new field isn't one.
    static let listVersion = 1
    static let interval: TimeInterval = 60
    /// How soon a flag turned on is noticed.
    static let offInterval: TimeInterval = 30
    static let notCrowRetry: TimeInterval = 10 * 60
    static let maxAtOnce = 16
    /// On a large tailnet the rest wait for the next pass.
    static let maxPerPass = 64

    /// Why one of the operator's machines isn't in the list of peers.
    enum NotPeer: String, Sendable {
        case offline
        case notAsked = "not_asked"
        case noAnswer = "no_answer"
        case notCrow = "not_crow"
        /// It gives this machine's own id.
        case thisMachineID = "this_machine_id"
        /// Another machine gives the same id, so neither can be told apart.
        case duplicateMachineID = "duplicate_machine_id"
    }

    private struct Record {
        var node: TailscaleStatus.Node
        /// The last one it gave. Kept while the machine is away.
        var descriptor: CrowPeerDescriptor?
        var lastOKAt: Date?
        var lastAskedAt: Date?
        /// Nil right after a good answer.
        var lastAnswer: PeerProbe.Answer?

        /// Online, and the last question got a good answer.
        var reachable: Bool {
            guard node.online, case .crow? = lastAnswer else { return false }
            return descriptor != nil
        }
    }

    /// Why ``verifiedAddress(of:)`` gives no address.
    enum VerifyError: Error, Equatable, LocalizedError {
        case off
        case unknown
        case unreachable(String)
        case otherMachine

        var errorDescription: String? {
            switch self {
            case .off: return "\(ExperimentSpec.machinesTailnet.key) is off"
            case .unknown: return "no Crow with that machine id was found on your tailnet"
            case .unreachable(let why): return "the machine can't be reached now: \(why)"
            case .otherMachine: return "another machine answers at that address now"
            }
        }
    }

    private let devRoot: String
    private let httpPort: Int
    private let identity: MachineIdentityStore
    private let tailscale: TailscaleCLI
    private let ask: @Sendable (String) async -> PeerProbe.Answer
    private let loadConfig: @Sendable (String) -> AppConfig?
    private let defaultLabel: @Sendable () -> String
    private let build: @Sendable () -> String
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void

    private var enabled = false
    private var records: [String: Record] = [:]
    private var pass: Task<Void, Never>?
    /// Tailscale's state (`Running`, …), `not_installed`, or nil before the
    /// first good read.
    private var state: String?
    private var readError: String?
    private var readAt: Date?
    private var checkedAt: Date?
    private var this: TailscaleStatus.Node?
    private var ownURL: String?

    init(
        devRoot: String,
        httpPort: Int,
        identity: MachineIdentityStore = .shared,
        tailscale: TailscaleCLI = .live(),
        ask: @escaping @Sendable (String) async -> PeerProbe.Answer = { await PeerProbe.ask($0) },
        loadConfig: @escaping @Sendable (String) -> AppConfig? = { ConfigStore.loadConfig(devRoot: $0) },
        defaultLabel: @escaping @Sendable () -> String = { MachineHost.shortHostName() },
        build: @escaping @Sendable () -> String = { CrowVersionHeader.current ?? "unknown" },
        now: @escaping @Sendable () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) }
    ) {
        self.devRoot = devRoot
        self.httpPort = httpPort
        self.identity = identity
        self.tailscale = tailscale
        self.ask = ask
        self.loadConfig = loadConfig
        self.defaultLabel = defaultLabel
        self.build = build
        self.now = now
        self.log = log
    }

    /// Run for the life of crowd.
    nonisolated func start() -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                let wait = await self.tick()
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// One pass if the flag is on, and the seconds until the next.
    @discardableResult
    func tick() async -> TimeInterval {
        await run(askAll: false)
        return enabled ? Self.interval : Self.offInterval
    }

    /// Ask every machine now, whatever it answered before.
    func refresh() async {
        // A pass under way may be past the machine the operator just set up.
        if let pass { await pass.value }
        await run(askAll: true)
    }

    /// One pass at a time: a caller that comes during one waits for it.
    private func run(askAll: Bool) async {
        if let pass { return await pass.value }
        let task = Task {
            await onePass(askAll: askAll)
            pass = nil
        }
        pass = task
        await task.value
    }

    /// Whether the flag is on. A config that can't be read (caught mid-write)
    /// changes nothing.
    private func updateEnabled() -> Bool {
        guard let config = loadConfig(devRoot) else { return enabled }
        let on = ExperimentFlags.isOn(.machinesTailnet, in: config)
        if on != enabled {
            log("[tailnet] \(ExperimentSpec.machinesTailnet.key) is \(on ? "on: looking for other Crows" : "off")")
        }
        enabled = on
        if !on {
            records = [:]
            (state, readError, readAt, checkedAt, this, ownURL) = (nil, nil, nil, nil, nil, nil)
        }
        return on
    }

    private func onePass(askAll: Bool) async {
        guard updateEnabled() else { return }
        await readTailscale()
        let at = now()
        let due = records.values.filter { record in
            guard record.node.online else { return false }
            guard !askAll, record.descriptor == nil, let asked = record.lastAskedAt else { return true }
            return at.timeIntervalSince(asked) >= Self.notCrowRetry
        }
        // Known Crows first, then whoever has waited longest.
        .sorted { a, b in
            if (a.descriptor != nil) != (b.descriptor != nil) { return a.descriptor != nil }
            return (a.lastAskedAt ?? .distantPast, a.node.dnsName) < (b.lastAskedAt ?? .distantPast, b.node.dnsName)
        }
        .prefix(Self.maxPerPass).map(\.node)

        var waiting = due[...]
        while !waiting.isEmpty {
            let batch = waiting.prefix(Self.maxAtOnce)
            waiting = waiting.dropFirst(Self.maxAtOnce)
            let ask = self.ask
            let asked = batch.map { node in (node, Task.detached { await ask(node.webURL) }) }
            for (node, task) in asked { note(await task.value, from: node) }
        }
        checkedAt = now()
    }

    /// Record what `node` answered, unless it went away or was renamed since.
    private func note(_ answer: PeerProbe.Answer, from node: TailscaleStatus.Node) {
        guard var record = records[node.id], record.node.dnsName == node.dnsName else { return }
        record.lastAskedAt = now()
        record.lastAnswer = answer
        switch answer {
        case .crow(let found):
            if record.descriptor?.machineID != found.machineID {
                log("[tailnet] found Crow \(found.label) (\(found.machineID)) at \(node.webURL)")
            }
            record.descriptor = found
            record.lastOKAt = now()
        case .notCrow:
            // It answered, so this isn't a machine that is asleep.
            record.descriptor = nil
        case .noAnswer:
            break
        }
        records[node.id] = record
    }

    // MARK: - Reading Tailscale

    /// False when `tailscale status` itself couldn't be read.
    @discardableResult
    private func readTailscale() async -> Bool {
        async let statusRead = tailscale.status()
        async let serveRead = tailscale.serveStatus()
        let (statusResult, serveResult) = await (statusRead, serveRead)
        readAt = now()
        let status: TailscaleStatus
        switch statusResult {
        case .failure(.notInstalled):
            status = TailscaleStatus(state: "not_installed", this: nil, peers: [])
        case .failure(.failed(let why)):
            // One bad read says nothing about the machines: keep what is known.
            noteReadError(why)
            return false
        case .success(let data):
            guard let parsed = TailscaleStatus.parse(data) else {
                noteReadError("tailscale status printed something Crow can't read")
                return false
            }
            status = parsed
        }
        state = status.state
        this = status.this
        var serveError: String?
        if !status.isRunning {
            ownURL = nil
        } else if let own = status.this {
            switch serveResult {
            case .success(let data): ownURL = TailscaleStatus.serveURL(data, dnsName: own.dnsName, port: httpPort)
            case .failure(.notInstalled): ownURL = nil
            case .failure(.failed(let why)): serveError = why
            }
        }
        noteReadError(serveError)

        var next: [String: Record] = [:]
        for var node in status.peers where node.isOperators && node.canRunCrow {
            if !status.isRunning { node.online = false }
            var record = records[node.id] ?? Record(node: node)
            // Another name is another address; and one that was away may have
            // been set up meanwhile.
            if record.node.dnsName != node.dnsName { record = Record(node: node) }
            if node.online, !record.node.online { record.lastAskedAt = nil }
            record.node = node
            next[node.id] = record
        }
        records = next
        return true
    }

    /// Logged when it changes, not once a minute.
    private func noteReadError(_ why: String?) {
        if let why, why != readError { log("[tailnet] \(why)") }
        readError = why
    }

    /// This machine's tailnet address for the heartbeat's `web_url`, or nil:
    /// `tailscale serve` sends nothing to crowd, or Tailscale isn't running.
    /// The caller checks the flag. After a start it reads Tailscale once
    /// instead of answering nil, which would clear the address in Corveil.
    func webURL() async -> String? {
        if readAt == nil { await readTailscale() }
        return ownURL
    }

    // MARK: - What was found

    /// The Crows found, each machine id once and never this machine's, and the
    /// operator's other machines with the reason they aren't in the first list.
    private func sorted() -> (peers: [(Record, CrowPeerDescriptor)], others: [(Record, NotPeer)]) {
        let me = UUID(uuidString: identity.current().machineID)?.uuidString
        var byID: [String: [(Record, CrowPeerDescriptor)]] = [:]
        var others: [(Record, NotPeer)] = []
        for record in records.values {
            if let found = record.descriptor {
                if found.machineID == me {
                    others.append((record, .thisMachineID))
                } else {
                    byID[found.machineID, default: []].append((record, found))
                }
                continue
            }
            let why: NotPeer
            if !record.node.online {
                why = .offline
            } else {
                switch record.lastAnswer {
                case .notCrow?: why = .notCrow
                case .noAnswer?: why = .noAnswer
                case .crow?, nil: why = .notAsked
                }
            }
            others.append((record, why))
        }
        var peers: [(Record, CrowPeerDescriptor)] = []
        for group in byID.values {
            // A machine added to Tailscale again leaves its old entry behind,
            // offline. Two that answer at once are two machines.
            let answering = group.filter { $0.0.reachable }
            if answering.count <= 1, let best = answering.first
                ?? group.max(by: { ($0.0.lastOKAt ?? .distantPast) < ($1.0.lastOKAt ?? .distantPast) }) {
                peers.append(best)
                others += group.filter { $0.0.node.id != best.0.node.id }.map { ($0.0, .duplicateMachineID) }
            } else {
                others += group.map { ($0.0, .duplicateMachineID) }
            }
        }
        return (peers.sorted { $0.0.node.dnsName < $1.0.node.dnsName },
                others.sorted { $0.0.node.dnsName < $1.0.node.dnsName })
    }

    /// The address of the Crow with `machineID`, checked now: call this before
    /// sending that machine any credential, and send it to this address only,
    /// following no redirect.
    ///
    /// It reads Tailscale again, so the address still belongs to the machine
    /// that was found there, and asks for its descriptor again, so the same
    /// Crow answers. An address that was given to another machine fails here.
    ///
    /// The machine id itself is public, so this proves which tailnet machine
    /// answers (its HTTPS certificate is for that name) and that it claims the
    /// right id. It doesn't prove that a machine of the operator's wasn't taken
    /// over. A credential should be good for one machine only.
    func verifiedAddress(of machineID: String) async throws -> String {
        guard updateEnabled() else { throw VerifyError.off }
        guard let id = UUID(uuidString: machineID)?.uuidString else { throw VerifyError.unknown }
        func find() -> Record? { sorted().peers.first { $0.1.machineID == id }?.0 }
        guard let before = find() else { throw VerifyError.unknown }
        guard await readTailscale() else {
            throw VerifyError.unreachable(readError ?? "tailscale status couldn't be read")
        }
        // Gone, or renamed: `readTailscale` forgot what it was.
        guard let node = records[before.node.id]?.node, node.dnsName == before.node.dnsName else {
            throw VerifyError.otherMachine
        }
        guard node.online else { throw VerifyError.unreachable("it is offline") }
        let answer = await ask(node.webURL)
        note(answer, from: node)
        switch answer {
        case .crow(let found) where found.machineID == id:
            // Not while a second machine gives the same id.
            guard find()?.node.id == node.id else { throw VerifyError.otherMachine }
            return node.webURL
        case .crow, .notCrow: throw VerifyError.otherMachine
        case .noAnswer(let why): throw VerifyError.unreachable(why)
        }
    }

    /// `crow machines peers`. With the flag off, only the flag and this machine.
    func snapshot() -> [String: JSONValue] {
        let on = updateEnabled()
        let record = identity.current()
        func date(_ d: Date?) -> JSONValue { d.map { .string(machineISOString($0)) } ?? .null }
        func text(_ s: String?) -> JSONValue { s.map(JSONValue.string) ?? .null }
        func why(_ answer: PeerProbe.Answer?) -> JSONValue {
            if case .noAnswer(let why)? = answer { return .string(why) }
            return .null
        }
        let (peers, others) = sorted()
        return [
            "version": .int(Self.listVersion),
            "flag": .object(["key": .string(ExperimentSpec.machinesTailnet.key), "on": .bool(on)]),
            "tailscale": .object([
                "state": text(state), "error": text(readError), "checked_at": date(checkedAt),
            ]),
            "this_machine": .object([
                "machine_id": .string(record.machineID),
                "label": .string(MachineIdentity.effectiveLabel(record, defaultLabel: defaultLabel())),
                "build": .string(build()),
                "protocol": .int(CrowPeerDescriptor.currentProtocol),
                "node": text(this?.name),
                "web_url": text(ownURL),
                "hint": text(hint()),
            ]),
            "peers": .array(peers.map { record, found in
                .object([
                    "machine_id": .string(found.machineID),
                    "label": .string(found.label),
                    "build": .string(found.build),
                    "protocol": .int(found.protocolVersion),
                    "web_url": .string(record.node.webURL),
                    "node": .string(record.node.name),
                    "os": .string(record.node.os),
                    "owner": text(record.node.owner),
                    "online": .bool(record.node.online),
                    "reachable": .bool(record.reachable),
                    "path": text(record.node.path?.rawValue),
                    "last_seen_at": date(record.node.lastSeen),
                    "last_ok_at": date(record.lastOKAt),
                    "last_error": why(record.lastAnswer),
                ])
            }),
            "others": .array(others.map { record, reason in
                .object([
                    "node": .string(record.node.name),
                    "os": .string(record.node.os),
                    "online": .bool(record.node.online),
                    "reason": .string(reason.rawValue),
                    "error": reason == .noAnswer ? why(record.lastAnswer) : .null,
                ])
            }),
        ]
    }

    /// What keeps other Crows from finding this one.
    private func hint() -> String? {
        guard state == "Running", this != nil, readError == nil else { return nil }
        guard let ownURL else {
            return "Other machines can't reach this Crow: tailscale serve doesn't send HTTPS to port \(httpPort). "
                + "Set a web password if there is none, then run tailscale serve --bg \(httpPort)"
        }
        guard ownURL != this?.webURL else { return nil }
        return "Other Crows look on HTTPS port 443, and this one is served on another port"
    }
}
