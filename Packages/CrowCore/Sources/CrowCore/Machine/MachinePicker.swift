import Foundation

// Picking which machine a new session runs on (crow#1832), behind the
// `machines.picker` trial flag.
//
// The New Manager dialog's Host select, `crow create-manager --host` and
// `crow dispatch --host auto` pick among this machine and the owner's other
// machines registered in Corveil. A machine's load rides its heartbeat
// (`resources`, sampled by ``HostResourceSampler``); its weight is this
// crowd's own (`crow machines weight`). The scorer is a port of T3 Code's
// `chooseLoadBalancedEnvironment` (pingdotgg/t3code, MIT), with freshness
// counted in heartbeats: Corveil hears from a machine every 30 s, so a sample
// is fresh for 90 s, not T3's 15.

extension ExperimentSpec {
    /// crow#1832: pick the machine a new session runs on, or let Crow pick the
    /// least-loaded one.
    ///
    /// While on, each heartbeat carries this machine's cores, CPU and memory
    /// (`resources`), the New Manager dialog and the new-session draft
    /// (crow#1941) get a Host select, and `crow create-manager --host`, `crow
    /// spawn-child --host` and `crow dispatch --host auto` pick with the
    /// scorer. Every pick is logged to `{devRoot}/.claude/machine-picks.jsonl`
    /// (`crow machines picks`). Needs `machines.identity` on (the heartbeat),
    /// and `machines.dispatch` on the machine that takes the session.
    public static let machinesPicker = ExperimentSpec(
        key: "machines.picker",
        summary: "Pick which machine a new Manager or session runs on (the Host select in New Manager and the "
            + "new-session draft, crow create-manager --host, crow spawn-child --host), or let Crow pick the "
            + "least-loaded one; heartbeats carry each machine's CPU and memory.",
        owner: "dhilgaertner",
        metric: "The always-on Mac mini's share of the sessions the picker placed: Managers started with a Host "
            + "and crow dispatch runs, from the pick log (crow machines picks --days 7 on the MacBook; before the "
            + "trial every Manager started on the MacBook, and one started without a Host isn't a pick).",
        scope: .global,
        issue: 1832)
}

// MARK: - Host resources

/// A machine's latest host sample (crow#1832): what the heartbeat sends as
/// `resources`, and what Corveil returns for each machine. Every field is
/// optional because Corveil keeps them that way: a sample with one missing
/// can't be scored.
public struct HostResources: Codable, Sendable, Equatable {
    /// Logical cores.
    public var cores: Int?
    /// The one-minute CPU average, 0 to 1. Nil before crowd has two readings.
    public var cpuUtilization: Double?
    public var memoryTotalBytes: Int64?
    /// Free memory plus what the system can drop at once (file cache).
    public var memoryAvailableBytes: Int64?
    /// When the sample was taken, by the sampling machine's clock.
    public var sampledAt: Date?

    public init(
        cores: Int?, cpuUtilization: Double?, memoryTotalBytes: Int64?, memoryAvailableBytes: Int64?,
        sampledAt: Date?
    ) {
        self.cores = cores
        self.cpuUtilization = cpuUtilization
        self.memoryTotalBytes = memoryTotalBytes
        self.memoryAvailableBytes = memoryAvailableBytes
        self.sampledAt = sampledAt
    }

    /// Corveil's limits (`parseCrowMachineResources`): it refuses the whole
    /// heartbeat (400) for a value outside them.
    public static let maxCores = 4096
    public static let maxMemoryBytes = Int64(1) << 50

    /// Available memory as a share of the total, 0 to 1. Nil without both.
    public var freeMemoryFraction: Double? {
        guard let total = memoryTotalBytes, let available = memoryAvailableBytes, total > 0 else { return nil }
        return min(1, max(0, Double(available) / Double(total)))
    }

    /// This sample within Corveil's limits, so a bad reading can never cost
    /// the heartbeat: a value it would refuse is left out (cores, memory) or
    /// clamped (CPU), and available memory is cut to the total.
    public func clampedForCorveil() -> HostResources {
        var out = self
        if let cores, !(1...Self.maxCores).contains(cores) { out.cores = nil }
        if let cpu = cpuUtilization {
            out.cpuUtilization = cpu.isFinite ? min(1, max(0, cpu)) : nil
        }
        if let total = memoryTotalBytes, !(0...Self.maxMemoryBytes).contains(total) { out.memoryTotalBytes = nil }
        if let available = memoryAvailableBytes, !(0...Self.maxMemoryBytes).contains(available) {
            out.memoryAvailableBytes = nil
        }
        if let total = out.memoryTotalBytes, let available = out.memoryAvailableBytes, available > total {
            out.memoryAvailableBytes = total
        }
        return out
    }

    enum CodingKeys: String, CodingKey {
        case cores
        case cpuUtilization = "cpu_utilization"
        case memoryTotalBytes = "memory_total_bytes"
        case memoryAvailableBytes = "memory_available_bytes"
        case sampledAt = "sampled_at"
    }

    /// `sampled_at` is RFC 3339 text, as Corveil requires; a nil field is left out.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(cores, forKey: .cores)
        try c.encodeIfPresent(cpuUtilization, forKey: .cpuUtilization)
        try c.encodeIfPresent(memoryTotalBytes, forKey: .memoryTotalBytes)
        try c.encodeIfPresent(memoryAvailableBytes, forKey: .memoryAvailableBytes)
        try c.encodeIfPresent(sampledAt.map(MachinePicker.rfc3339), forKey: .sampledAt)
    }

    /// Tolerant: a field of the wrong type reads as missing.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cores = (try? c.decodeIfPresent(Int.self, forKey: .cores)) ?? nil
        cpuUtilization = (try? c.decodeIfPresent(Double.self, forKey: .cpuUtilization)) ?? nil
        memoryTotalBytes = (try? c.decodeIfPresent(Int64.self, forKey: .memoryTotalBytes)) ?? nil
        memoryAvailableBytes = (try? c.decodeIfPresent(Int64.self, forKey: .memoryAvailableBytes)) ?? nil
        sampledAt = ((try? c.decodeIfPresent(String.self, forKey: .sampledAt)) ?? nil).flatMap(MachinePicker.parseDate)
    }

    /// A machine row's `resources` from `GET /api/crow/machines`, read with
    /// `JSONSerialization`. Nil when it isn't an object.
    public static func parse(_ any: Any?) -> HostResources? {
        guard let o = any as? [String: Any] else { return nil }
        // A JSON true or false reads as an NSNumber too, and on Darwin a 0 or
        // 1 casts to Bool, so `is Bool` would drop an idle machine's CPU of 0
        // (Go writes it so), a full 1, or one core. Tell them apart by text.
        func number(_ key: String) -> NSNumber? {
            guard let n = o[key] as? NSNumber,
                  let data = try? JSONSerialization.data(withJSONObject: n, options: [.fragmentsAllowed]),
                  let text = String(data: data, encoding: .utf8), text != "true", text != "false" else { return nil }
            return n
        }
        func int64(_ key: String) -> Int64? { number(key)?.int64Value }
        func double(_ key: String) -> Double? { number(key)?.doubleValue }
        return HostResources(
            cores: int64("cores").map { Int(clamping: $0) },
            cpuUtilization: double("cpu_utilization"),
            memoryTotalBytes: int64("memory_total_bytes"),
            memoryAvailableBytes: int64("memory_available_bytes"),
            sampledAt: (o["sampled_at"] as? String).flatMap(MachinePicker.parseDate))
    }
}

// MARK: - Weights

/// How much this crowd likes sending work to a machine (crow#1832), T3's
/// four steps. Kept per crowd in `machine.json`, keyed by machine id; a
/// machine with none set is ``normal``.
public enum MachineWeight: String, Codable, Sendable, CaseIterable {
    case prefer
    case normal
    case less
    /// Never picked automatically; still yours to pick by hand.
    case manual

    /// The score multiplier: 100, 50, 25 and 0.
    public var value: Int {
        switch self {
        case .prefer: return 100
        case .normal: return 50
        case .less: return 25
        case .manual: return 0
        }
    }

    /// As Settings shows it: Prefer, Normal, Less often, Manual only.
    public var label: String {
        switch self {
        case .prefer: return "Prefer"
        case .normal: return "Normal"
        case .less: return "Less often"
        case .manual: return "Manual only"
        }
    }

    /// `prefer`, `normal`, `less` or `manual`, in any case; `less-often` and
    /// `manual-only` too.
    public init?(argument raw: String) {
        let word = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: " ", with: "-")
        switch word {
        case "prefer": self = .prefer
        case "normal": self = .normal
        case "less", "less-often": self = .less
        case "manual", "manual-only": self = .manual
        default: return nil
        }
    }
}

// MARK: - Candidates

/// One machine the picker may choose (crow#1832).
public struct MachineCandidate: Sendable, Equatable {
    /// How a session would get to it.
    public enum Route: String, Sendable, Equatable {
        /// This machine, through `create-manager`: its load, weight and the
        /// agent are checked; the RPC checks the workspace itself.
        case local
        /// Through Corveil dispatch: another machine, or this one when `crow
        /// dispatch --host auto` sends to itself. Everything is checked.
        case dispatch
    }

    public var machineUID: String
    public var label: String
    public var isThisMachine: Bool
    public var route: Route
    public var online: Bool
    public var alwaysOn: Bool
    public var weight: MachineWeight
    public var resources: HostResources?
    /// The workspaces it registered with this gateway.
    public var workspaces: [String]
    public var agentKinds: [String]
    /// What it said it takes from dispatch. Nil when unknown: Corveil doesn't
    /// keep the heartbeat's dispatch block today, so a remote machine's is
    /// unknown. A machine that isn't polling refuses nothing, so a run pinned
    /// to it would wait unclaimed: Automatic passes over an unknown one
    /// (``MachineSkip/dispatchUnconfirmed``), and you can still pick it.
    public var dispatch: MachineHeartbeatBody.Capabilities.Dispatch?
    /// Why its own dispatch policy would refuse the session, when crowd asked
    /// it (``MachineSkip/refusedHere``). Only this machine's can be asked:
    /// another machine's policy runs where the run lands.
    public var dispatchRefusal: String?
    /// When Corveil last heard from it, by Corveil's clock. A sample can't be
    /// newer than the heartbeat that carried it, so this bounds a sample
    /// stamped by a clock that runs ahead. Nil for this machine.
    public var lastSeenAt: Date?

    public init(
        machineUID: String, label: String, isThisMachine: Bool = false, route: Route = .dispatch,
        online: Bool = true, alwaysOn: Bool = false, weight: MachineWeight = .normal,
        resources: HostResources? = nil, workspaces: [String] = [], agentKinds: [String] = [],
        dispatch: MachineHeartbeatBody.Capabilities.Dispatch? = nil,
        dispatchRefusal: String? = nil, lastSeenAt: Date? = nil
    ) {
        self.machineUID = machineUID
        self.label = label
        self.isThisMachine = isThisMachine
        self.route = route
        self.online = online
        self.alwaysOn = alwaysOn
        self.weight = weight
        self.resources = resources
        self.workspaces = workspaces
        self.agentKinds = agentKinds
        self.dispatch = dispatch
        self.dispatchRefusal = dispatchRefusal
        self.lastSeenAt = lastSeenAt
    }
}

/// What the session needs from the machine it runs on.
public struct MachinePickRequest: Sendable, Equatable {
    /// The workspace it runs in. Nil: not checked (`crow machines list`
    /// without `--workspace`).
    public var workspace: String?
    /// The agent kind it names, if any.
    public var agent: String?
    /// What kind of session it is. Nil: not checked.
    public var mode: MachineDispatchMode?
    /// Whether it has a first message. Corveil queues a Manager for another
    /// machine only with one, so without it only this machine can take it.
    public var hasPrompt: Bool
    /// The first message's size in UTF-8 bytes, when known. Corveil's
    /// dispatch takes up to ``MachinePicker/dispatchPromptMaxBytes``.
    public var promptBytes: Int?
    /// A ticketless work session (`spawn-child --host`, the new-session
    /// draft's Host, crow#1941). Another machine starts one only with the
    /// `threads.children` trial and the SDK runtime for work sessions on, the
    /// repo tracked by the workspace, and a clone of it in the workspace's
    /// folder, none of which it advertises. So
    /// Automatic passes over every machine reached through dispatch
    /// (``MachineSkip/ticketlessUnconfirmed``); by hand you may still pick one.
    public var ticketless: Bool

    public init(
        workspace: String? = nil, agent: String? = nil, mode: MachineDispatchMode? = nil, hasPrompt: Bool = true,
        promptBytes: Int? = nil, ticketless: Bool = false
    ) {
        self.workspace = workspace
        self.agent = agent
        self.mode = mode
        self.hasPrompt = hasPrompt
        self.promptBytes = promptBytes
        self.ticketless = ticketless
    }
}

/// Why a machine wasn't picked, or can't be.
public enum MachineSkip: String, Sendable, Equatable, CaseIterable {
    case offline
    case workspaceMissing = "workspace_missing"
    case agentMissing = "agent_missing"
    case dispatchOff = "dispatch_off"
    /// This machine's own dispatch policy would refuse the run
    /// (``MachineCandidate/dispatchRefusal`` says why), so a run pinned here
    /// would be claimed and failed.
    case refusedHere = "refused_here"
    case needsPrompt = "needs_prompt"
    /// A first message over Corveil's dispatch limit.
    case promptTooLong = "prompt_too_long"
    /// A fresh sample at 95% CPU or more.
    case busy
    /// A fresh sample with 5% of memory free or less.
    case lowMemory = "low_memory"
    /// Weight 0: picked only by hand.
    case manualOnly = "manual_only"
    /// A ticketless session (``MachinePickRequest/ticketless``) reached
    /// through dispatch: whether the machine can start one isn't advertised,
    /// so Automatic doesn't send it there (crow#1941).
    case ticketlessUnconfirmed = "ticketless_unconfirmed"
    /// Reached through dispatch, but whether it takes dispatch is unknown
    /// (Corveil doesn't report another machine's opt-in). A machine that
    /// isn't opted in never polls, so Automatic doesn't send it anything.
    case dispatchUnconfirmed = "dispatch_unconfirmed"
    /// No sample, or one missing its cores, CPU or memory.
    case noSample = "no_sample"
    /// Sampled more than ``MachinePicker/freshFor`` ago.
    case staleSample = "stale_sample"
    /// Sampled more than ``MachinePicker/futureSlack`` in the future.
    case futureSample = "future_sample"

    /// Whether it also rules out picking the machine by hand. The sample,
    /// weight and opt-in reasons only keep Automatic away: a machine with no
    /// sample yet, one you set to Manual only, or one whose opt-in Corveil
    /// doesn't report is still yours to pick.
    public var blocksManualPick: Bool {
        switch self {
        case .offline, .workspaceMissing, .agentMissing, .dispatchOff, .refusedHere, .needsPrompt, .promptTooLong,
             .busy, .lowMemory:
            return true
        case .manualOnly, .ticketlessUnconfirmed, .dispatchUnconfirmed, .noSample, .staleSample, .futureSample:
            return false
        }
    }

    /// A short phrase for the Host select and the CLI.
    public var text: String {
        switch self {
        case .offline: return "offline"
        case .workspaceMissing: return "workspace missing"
        case .agentMissing: return "agent not installed"
        case .dispatchOff: return "dispatch off"
        case .refusedHere: return "its dispatch would refuse it"
        case .needsPrompt: return "needs a first message"
        case .promptTooLong: return "first message over 16 KB"
        case .busy: return "over 95% CPU"
        case .lowMemory: return "low memory"
        case .manualOnly: return "manual only"
        case .ticketlessUnconfirmed: return "ticketless sessions not confirmed"
        case .dispatchUnconfirmed: return "dispatch not confirmed"
        case .noSample: return "no load sample"
        case .staleSample: return "load sample out of date"
        case .futureSample: return "load sample from the future (clock skew)"
        }
    }
}

/// One machine as the picker saw it: its score, or why it was skipped.
public struct MachineEvaluation: Sendable, Equatable {
    public var candidate: MachineCandidate
    public var skip: MachineSkip?
    /// `weight × cores × (1 − cpu) × free memory`: set when the sample was
    /// fresh and complete, even if a weight of 0 or another reason skipped it.
    public var score: Double?
    /// The fresh sample's CPU and free-memory share, for the log and the CLI.
    public var cpu: Double?
    public var freeMemory: Double?

    /// Whether it may be picked by hand. This machine, starting the session
    /// itself, always may: its load is shown, not held against you.
    public var pickable: Bool { candidate.route == .local || skip?.blocksManualPick != true }

    /// Why it was skipped, in full: the policy's own words for
    /// ``MachineSkip/refusedHere``, else the skip's phrase.
    public var reason: String? {
        skip == .refusedHere ? candidate.dispatchRefusal ?? skip?.text : skip?.text
    }

    /// Reached through dispatch with an opt-in Corveil doesn't report,
    /// whatever reason is shown: a machine with no load sample shows that
    /// first, since it explains more.
    public var dispatchUnconfirmed: Bool { candidate.route == .dispatch && candidate.dispatch == nil }

    /// Passed over only for reasons that leave its rank unknown, not
    /// ruled out: an unknown opt-in, and no fresh sample to score.
    var couldStillRankFirst: Bool {
        guard dispatchUnconfirmed else { return false }
        switch skip {
        case .dispatchUnconfirmed?, .noSample?, .staleSample?, .futureSample?: return true
        default: return false
        }
    }
}

/// The picker's answer: what it chose (nil when no machine fits) and every
/// machine's evaluation, in the order given.
public struct MachinePick: Sendable, Equatable {
    public var chosen: MachineEvaluation?
    public var evaluations: [MachineEvaluation]
    /// A machine whose opt-in is unknown that would, or might, have been
    /// chosen if that opt-in were a yes: one that scores best, or one with
    /// no fresh sample (its own `machines.picker` off, or an older Crow), so
    /// its rank can't be known, unless an always-on pick beats it anyway.
    /// Nil when the pick stands either way.
    public var unconfirmedBest: MachineEvaluation?

    public init(chosen: MachineEvaluation?, evaluations: [MachineEvaluation], unconfirmedBest: MachineEvaluation? = nil) {
        self.chosen = chosen
        self.evaluations = evaluations
        self.unconfirmedBest = unconfirmedBest
    }

    /// "No machine can take it: studio (offline), mini (over 95% CPU)".
    public var noFitMessage: String {
        let reasons = evaluations.map { e in "\(e.candidate.label) (\(e.reason ?? "not chosen"))" }
        return "No machine can take it: " + (reasons.isEmpty ? "none registered" : reasons.joined(separator: ", "))
    }

    /// The best machine, or one with no fresh sample that might be, was
    /// passed over only because its dispatch opt-in is unknown
    /// (``unconfirmedBest``). `crow dispatch --host auto` then leaves the run
    /// to Corveil's own routing (the first opted-in machine to poll takes
    /// it), as it did before the picker, rather than pinning it to the next
    /// best. So turning the trial on takes a run away from a machine `auto`
    /// reached before only when the picker rules that machine out (busy, low
    /// memory, Manual only) or ranks a machine that can take the run above
    /// it. A Manager can't be left to Corveil: Automatic keeps it to
    /// ``chosen``, and the dialog says which machine it passed over.
    public var leftToCorveil: Bool { unconfirmedBest != nil }
}

// MARK: - The scorer

/// The scorer (crow#1832): pure, so its rules are unit-tested.
public enum MachinePicker {
    /// How long a sample counts as current: three of Corveil's 30 s
    /// heartbeats, the same window Corveil uses for online.
    public static let freshFor: TimeInterval = 90
    /// How far in the future a sample may be stamped (another machine's
    /// clock running ahead) before it is ignored.
    public static let futureSlack: TimeInterval = 5
    /// A machine at this CPU or above is skipped.
    public static let busyCPU = 0.95
    /// A machine with this share of memory free or less is skipped.
    public static let lowMemory = 0.05
    /// The longest first message Corveil's dispatch queues, in bytes.
    public static let dispatchPromptMaxBytes = 16 * 1024

    /// Score one machine for `request` at `now`.
    ///
    /// The reasons are checked in this order, so the one shown is the most
    /// useful: what the machine can't do at all (offline, workspace, agent,
    /// dispatch, first message), then a fresh sample's CPU and memory, then a
    /// ticketless session another machine may not take, then Manual only,
    /// then a sample that is missing, stale or future-dated, then
    /// an unconfirmed dispatch opt-in (``MachineEvaluation/dispatchUnconfirmed``
    /// says so whatever is shown). Every reason before Manual only also rules
    /// out a pick by hand, so none of those is hidden behind one that
    /// doesn't.
    ///
    /// A sample's time is the earlier of its own stamp and Corveil's receipt
    /// of the heartbeat that carried it, so another machine's clock running
    /// ahead doesn't make its sample look as if it came from the future.
    public static func evaluate(_ c: MachineCandidate, for request: MachinePickRequest, now: Date) -> MachineEvaluation {
        var e = MachineEvaluation(candidate: c)
        if let r = c.resources, let at = sampleTime(r, c), let cores = r.cores, let cpu = r.cpuUtilization,
           let free = r.freeMemoryFraction, cores > 0, cpu.isFinite,
           now.timeIntervalSince(at) <= freshFor, at.timeIntervalSince(now) <= futureSlack {
            e.cpu = cpu
            e.freeMemory = free
            e.score = Double(c.weight.value) * Double(cores) * (1 - cpu) * free
        }
        e.skip = capabilitySkip(c, request) ?? loadSkip(c, request, now: now, evaluated: e)
        return e
    }

    private static func capabilitySkip(_ c: MachineCandidate, _ request: MachinePickRequest) -> MachineSkip? {
        guard c.route == .dispatch else {
            // create-manager falls back to its default agent for one that
            // isn't installed here, so Automatic mustn't pick this machine
            // for it. By hand it stays yours to pick, as ever.
            if let agent = request.agent, !contains(c.agentKinds, agent) { return .agentMissing }
            return nil
        }
        if !c.online { return .offline }
        if let ws = request.workspace, !contains(c.workspaces, ws) { return .workspaceMissing }
        if let agent = request.agent, !contains(c.agentKinds, agent) { return .agentMissing }
        if let d = c.dispatch {
            if !d.enabled { return .dispatchOff }
            if let ws = request.workspace, !contains(d.workspaces, ws) { return .dispatchOff }
            if let mode = request.mode, !contains(d.kinds, mode.rawValue) { return .dispatchOff }
        }
        if request.mode == .manager, !request.hasPrompt { return .needsPrompt }
        if let bytes = request.promptBytes, bytes > dispatchPromptMaxBytes { return .promptTooLong }
        if c.dispatchRefusal != nil { return .refusedHere }
        return nil
    }

    private static func loadSkip(
        _ c: MachineCandidate, _ request: MachinePickRequest, now: Date, evaluated e: MachineEvaluation
    ) -> MachineSkip? {
        if let cpu = e.cpu, cpu >= busyCPU { return .busy }
        if let free = e.freeMemory, free <= lowMemory { return .lowMemory }
        // Before the sample and opt-in reasons: whatever they are, Automatic
        // wouldn't send it a ticketless session, so neither makes it a
        // machine that might have ranked first (``MachinePick/unconfirmedBest``).
        if request.ticketless, c.route == .dispatch { return .ticketlessUnconfirmed }
        if c.weight.value <= 0 { return .manualOnly }
        if e.score == nil {
            guard let r = c.resources else { return .noSample }
            if let at = sampleTime(r, c) {
                if now.timeIntervalSince(at) > freshFor { return .staleSample }
                if at.timeIntervalSince(now) > futureSlack { return .futureSample }
            }
            return .noSample
        }
        if c.route == .dispatch, c.dispatch == nil { return .dispatchUnconfirmed }
        return nil
    }

    /// When the sample was taken, as best this machine can tell: its stamp,
    /// or Corveil's receipt of it if that is earlier.
    private static func sampleTime(_ r: HostResources, _ c: MachineCandidate) -> Date? {
        guard let at = r.sampledAt else { return nil }
        guard let seen = c.lastSeenAt else { return at }
        return min(at, seen)
    }

    /// Choose among `candidates` for `request`, T3's way: the highest score
    /// among the machines nothing skipped, except that an always-on machine
    /// beats any machine that isn't, whatever the scores. A tie goes to the
    /// first in `candidates` (callers put this machine first).
    ///
    /// It also works out the pick as if every unknown dispatch opt-in were a
    /// yes; when that one is a machine whose opt-in is unknown, it is
    /// ``MachinePick/unconfirmedBest``. So is such a machine with no fresh
    /// sample, whose rank can't be known, unless the pick is always-on and
    /// it isn't (an always-on machine wins whatever the scores); an always-on
    /// one goes first.
    public static func pick(_ candidates: [MachineCandidate], for request: MachinePickRequest, now: Date) -> MachinePick {
        let evaluations = candidates.map { evaluate($0, for: request, now: now) }
        let chosen = best(evaluations) { $0.skip == nil }
        let ifConfirmed = best(evaluations) { $0.skip == nil || $0.skip == .dispatchUnconfirmed }
        var unconfirmedBest = ifConfirmed?.skip == .dispatchUnconfirmed ? ifConfirmed : nil
        if unconfirmedBest == nil {
            let leaderStays = ifConfirmed?.candidate.alwaysOn == true
            let unknown = evaluations.filter {
                $0.couldStillRankFirst && $0.score == nil && (!leaderStays || $0.candidate.alwaysOn)
            }
            unconfirmedBest = unknown.first(where: \.candidate.alwaysOn) ?? unknown.first
        }
        return MachinePick(chosen: chosen, evaluations: evaluations, unconfirmedBest: unconfirmedBest)
    }

    /// The winner among the evaluations `eligible` lets in: always-on first,
    /// then the highest score, the first on a tie.
    private static func best(
        _ evaluations: [MachineEvaluation], _ eligible: (MachineEvaluation) -> Bool
    ) -> MachineEvaluation? {
        var chosen: MachineEvaluation?
        var top = 0.0
        var chosenStays = false
        for e in evaluations where eligible(e) {
            guard let score = e.score else { continue }
            let stays = e.candidate.alwaysOn
            if stays == chosenStays ? score > top : stays {
                chosen = e
                top = score
                chosenStays = stays
            }
        }
        return chosen
    }

    /// Whether `list` names `value`, ignoring case: workspace names are
    /// matched like `crow dispatch` matches them.
    static func contains(_ list: [String], _ value: String) -> Bool {
        list.contains { $0.caseInsensitiveCompare(value) == .orderedSame }
    }

    /// `2026-12-22T16:28:19Z`: what Corveil parses as RFC 3339.
    public static func rfc3339(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    /// An RFC 3339 time with or without a fraction of any length (Go writes
    /// up to nine digits, which `ISO8601DateFormatter` doesn't read
    /// everywhere): the fraction is cut to milliseconds first.
    public static func parseDate(_ raw: String) -> Date? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if let dot = text.firstIndex(of: "."),
           let end = text[dot...].firstIndex(where: { !$0.isNumber && $0 != "." }) {
            let digits = text[text.index(after: dot)..<end]
            text = String(text[..<dot]) + "." + String((digits + "000").prefix(3)) + String(text[end...])
        }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFraction.date(from: text) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }
}
