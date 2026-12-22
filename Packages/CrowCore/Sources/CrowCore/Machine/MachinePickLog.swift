import Foundation

/// One pick (crow#1832), as a line of `{devRoot}/.claude/machine-picks.jsonl`:
/// when, whether it was picked by hand or by Automatic, what it was for, the
/// machine chosen, and how every candidate looked at that moment. `crow
/// machines picks` sums them; it is the `machines.picker` trial's measure.
public struct MachinePickLogEntry: Codable, Sendable, Equatable {
    /// One candidate as the picker saw it.
    public struct Candidate: Codable, Sendable, Equatable {
        public var machineUID: String
        public var label: String
        public var thisMachine: Bool
        public var online: Bool
        public var weight: String
        public var cpu: Double?
        public var freeMemory: Double?
        public var score: Double?
        /// A ``MachineSkip`` raw value; nil when it could have been chosen.
        public var skip: String?

        public init(
            machineUID: String, label: String, thisMachine: Bool, online: Bool, weight: String,
            cpu: Double? = nil, freeMemory: Double? = nil, score: Double? = nil, skip: String? = nil
        ) {
            self.machineUID = machineUID
            self.label = label
            self.thisMachine = thisMachine
            self.online = online
            self.weight = weight
            self.cpu = cpu
            self.freeMemory = freeMemory
            self.score = score
            self.skip = skip
        }

        public init(_ e: MachineEvaluation) {
            self.init(
                machineUID: e.candidate.machineUID, label: e.candidate.label,
                thisMachine: e.candidate.isThisMachine, online: e.candidate.online,
                weight: e.candidate.weight.rawValue, cpu: e.cpu, freeMemory: e.freeMemory,
                score: e.score, skip: e.skip?.rawValue)
        }

        enum CodingKeys: String, CodingKey {
            case machineUID = "machine_uid"
            case label
            case thisMachine = "this_machine"
            case online, weight, cpu
            case freeMemory = "free_memory"
            case score, skip
        }
    }

    /// The machine a pick went to.
    public struct Chosen: Codable, Sendable, Equatable {
        public var machineUID: String
        public var label: String
        public var thisMachine: Bool

        public init(machineUID: String, label: String, thisMachine: Bool) {
            self.machineUID = machineUID
            self.label = label
            self.thisMachine = thisMachine
        }

        enum CodingKeys: String, CodingKey {
            case machineUID = "machine_uid"
            case label
            case thisMachine = "this_machine"
        }
    }

    public var at: Date
    /// `manual` or `automatic`.
    public var mode: String
    /// The verb that picked: `create-manager` or `dispatch`.
    public var via: String
    public var workspace: String?
    /// `manager`, `work`, `explore` or `review`.
    public var kind: String?
    public var agent: String?
    /// Nil when no machine could take it, or when `crow dispatch --host auto`
    /// left the run to Corveil's routing (outcome `queued`).
    public var chosen: Chosen?
    public var candidates: [Candidate]
    /// `started` (here), `queued` (sent to another machine) or `failed`.
    public var outcome: String
    public var error: String?
    /// Why the other machines weren't asked (the workspace's gateway can't
    /// be used, or didn't answer): the pick was among this machine alone.
    public var othersUnasked: String?
    public var sessionID: String?
    public var runID: String?

    public init(
        at: Date, automatic: Bool, via: String, workspace: String?, kind: String?, agent: String?,
        chosen: Chosen?, candidates: [Candidate], outcome: String, error: String? = nil,
        othersUnasked: String? = nil, sessionID: String? = nil, runID: String? = nil
    ) {
        self.at = at
        self.mode = automatic ? "automatic" : "manual"
        self.via = via
        self.workspace = workspace
        self.kind = kind
        self.agent = agent
        self.chosen = chosen
        self.candidates = candidates
        self.outcome = outcome
        self.error = error
        self.othersUnasked = othersUnasked
        self.sessionID = sessionID
        self.runID = runID
    }

    public var automatic: Bool { mode == "automatic" }

    enum CodingKeys: String, CodingKey {
        case at, mode, via, workspace, kind, agent, chosen, candidates, outcome, error
        case othersUnasked = "others_unasked"
        case sessionID = "session_id"
        case runID = "run_id"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(MachinePicker.rfc3339(at), forKey: .at)
        try c.encode(mode, forKey: .mode)
        try c.encode(via, forKey: .via)
        try c.encodeIfPresent(workspace, forKey: .workspace)
        try c.encodeIfPresent(kind, forKey: .kind)
        try c.encodeIfPresent(agent, forKey: .agent)
        try c.encodeIfPresent(chosen, forKey: .chosen)
        try c.encode(candidates, forKey: .candidates)
        try c.encode(outcome, forKey: .outcome)
        try c.encodeIfPresent(error, forKey: .error)
        try c.encodeIfPresent(othersUnasked, forKey: .othersUnasked)
        try c.encodeIfPresent(sessionID, forKey: .sessionID)
        try c.encodeIfPresent(runID, forKey: .runID)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decode(String.self, forKey: .at)
        guard let at = MachinePicker.parseDate(raw) else {
            throw DecodingError.dataCorruptedError(forKey: .at, in: c, debugDescription: "not an RFC 3339 time")
        }
        self.at = at
        mode = try c.decode(String.self, forKey: .mode)
        via = (try? c.decodeIfPresent(String.self, forKey: .via)) ?? nil ?? "create-manager"
        workspace = (try? c.decodeIfPresent(String.self, forKey: .workspace)) ?? nil
        kind = (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? nil
        agent = (try? c.decodeIfPresent(String.self, forKey: .agent)) ?? nil
        chosen = (try? c.decodeIfPresent(Chosen.self, forKey: .chosen)) ?? nil
        candidates = (try? c.decodeIfPresent([Candidate].self, forKey: .candidates)) ?? nil ?? []
        outcome = (try? c.decodeIfPresent(String.self, forKey: .outcome)) ?? nil ?? "failed"
        error = (try? c.decodeIfPresent(String.self, forKey: .error)) ?? nil
        othersUnasked = (try? c.decodeIfPresent(String.self, forKey: .othersUnasked)) ?? nil
        sessionID = (try? c.decodeIfPresent(String.self, forKey: .sessionID)) ?? nil
        runID = (try? c.decodeIfPresent(String.self, forKey: .runID)) ?? nil
    }

    /// One JSONL line, with no newline.
    public func line() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The entries of a JSONL file's text. A line that doesn't decode (cut
    /// short by a crash, say) is skipped.
    public static func parse(_ text: String) -> [MachinePickLogEntry] {
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { line in
            try? decoder.decode(MachinePickLogEntry.self, from: Data(line.utf8))
        }
    }
}

/// `crow machines picks`: the picks of the last few days, summed (crow#1832).
public struct MachinePickSummary: Sendable, Equatable {
    public struct Machine: Sendable, Equatable {
        public var machineUID: String
        public var label: String
        public var thisMachine: Bool
        public var picks: Int
        public var automatic: Int
        public var manual: Int
        /// This machine's share of the picks that started a session, 0 to 1.
        public var share: Double
    }

    public var since: Date
    /// Every pick in the window, failed ones included.
    public var total: Int
    /// Picks that started a session here or queued one on another machine.
    public var landed: Int
    public var automatic: Int
    public var manual: Int
    /// Picks where no machine could take the session.
    public var noFit: Int
    /// `crow dispatch --host auto` runs that no machine was confirmed for,
    /// left to Corveil's routing: whichever opted-in machine polls first.
    public var corveilRouted: Int
    /// Picks that failed after a machine was chosen.
    public var failed: Int
    /// Picks made among this machine alone, because the workspace's gateway
    /// couldn't be asked for the others: they say nothing of how the load
    /// spreads, so read the shares against them.
    public var othersUnasked: Int
    /// Automatic picks that landed on a machine that was, at that moment,
    /// offline or over the CPU or memory limit. The trial's target is 0. A
    /// machine you picked by hand isn't counted: starting a Manager on this
    /// machine while it is busy is yours to do.
    public var landedOnBlocked: Int
    /// By picks, most first, then by label.
    public var machines: [Machine]

    /// Sum `entries` from `since` on.
    public static func summarize(_ entries: [MachinePickLogEntry], since: Date) -> MachinePickSummary {
        let window = entries.filter { $0.at >= since }
        let landed = window.filter { $0.chosen != nil && $0.outcome != "failed" }
        var byID: [String: Machine] = [:]
        var blocked = 0
        for entry in landed {
            guard let chosen = entry.chosen else { continue }
            let key = chosen.machineUID.lowercased()
            var m = byID[key] ?? Machine(
                machineUID: chosen.machineUID, label: chosen.label, thisMachine: chosen.thisMachine,
                picks: 0, automatic: 0, manual: 0, share: 0)
            m.picks += 1
            if entry.automatic { m.automatic += 1 } else { m.manual += 1 }
            m.label = chosen.label
            byID[key] = m
            let seen = entry.candidates.first { $0.machineUID.lowercased() == key }
            if entry.automatic, let skip = seen?.skip.flatMap(MachineSkip.init(rawValue:)),
               [.offline, .busy, .lowMemory].contains(skip) {
                blocked += 1
            }
        }
        let machines = byID.values.map { m -> Machine in
            var m = m
            m.share = landed.isEmpty ? 0 : Double(m.picks) / Double(landed.count)
            return m
        }.sorted { ($0.picks, $1.label) > ($1.picks, $0.label) }
        return MachinePickSummary(
            since: since, total: window.count, landed: landed.count,
            automatic: window.filter(\.automatic).count, manual: window.filter { !$0.automatic }.count,
            noFit: window.filter { $0.chosen == nil && $0.outcome != "queued" }.count,
            corveilRouted: window.filter { $0.chosen == nil && $0.outcome == "queued" }.count,
            failed: window.filter { $0.chosen != nil && $0.outcome == "failed" }.count,
            othersUnasked: window.filter { $0.othersUnasked != nil }.count,
            landedOnBlocked: blocked, machines: machines)
    }
}
