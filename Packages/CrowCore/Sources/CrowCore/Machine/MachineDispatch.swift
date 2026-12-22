import Foundation

// Sending a session to another of your machines (crow#1824): what this
// machine accepts from Corveil's queue, and the trial flag behind it.
//
// Corveil (T11 of epic #1808) queues a `crow-session` worker run that only
// the requester's own machine can claim. This file holds the pure parts of
// crowd's side: the per-machine opt-in (`crow machine dispatch enable`), kept
// in `machine.json` beside the machine id so it never travels with a copied
// `config.json`, and the trial flag. The poller lives in crowd
// (`MachineDispatchService`).

extension ExperimentSpec {
    /// crow#1824: take Corveil-queued sessions addressed to this machine.
    ///
    /// While on, and while `crow machine dispatch enable` has opted this
    /// machine in, crowd polls each Corveil destination every 15 s for
    /// `crow-session` runs, checks each one against this machine's allowlist,
    /// asks the operator to approve a run that didn't come from the owner's
    /// own request, and starts the session through the guarded spawn paths.
    /// Needs `machines.identity` on too: Corveil lets only a registered,
    /// heartbeating machine claim a run.
    public static let machinesDispatch = ExperimentSpec(
        key: "machines.dispatch",
        summary: "Take sessions queued in Corveil for this machine (opt-in per machine with crow machine dispatch "
            + "enable): allowlisted workspaces and modes only, with an Inbox approval for any run you didn't send.",
        owner: "dhilgaertner",
        metric: "Sessions started by dispatch per week, and how many dispatch runs were refused, declined or failed.",
        scope: .global,
        issue: 1824)
}

/// What a dispatched session is (crow#1824): Corveil's `mode`.
public enum MachineDispatchMode: String, Codable, Sendable, CaseIterable, Comparable {
    /// A work session on an issue: `work-on-issue`.
    case work
    /// A read-only exploration of an issue: `work-on-issue` with `explore`.
    case explore
    /// A review of a pull request: `start-review`.
    case review
    /// A Manager with a prompt: `create-manager`.
    case manager

    public static func < (a: Self, b: Self) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

/// The agent a dispatched run names, checked against this machine: one rule
/// for ``MachineDispatchPolicy`` when a run arrives (crow#1824), and for the
/// picker before it pins a run to this machine (crow#1832). Whether the agent
/// is installed is checked apart.
public struct MachineDispatchAgents: Sendable, Equatable {
    /// The opt-in's `--agents`. Empty: any agent installed here.
    public var allowed: [String]
    /// The agent `work-on-issue` starts here. A work or explore run on an
    /// issue may name only it.
    public var workAgent: String

    public init(allowed: [String], workAgent: String) {
        self.allowed = allowed
        self.workAgent = workAgent
    }

    public enum Refusal: Sendable, Equatable {
        /// Not on the opt-in's `--agents` list.
        case notAllowed
        /// A review run names an agent: `start-review` picks the review's
        /// agent itself.
        case reviewNamesAgent
        /// A work or explore run names an agent other than the one this
        /// machine starts for it (Claude Code for ticketless work).
        case notStartedHere(String)
    }

    /// Why a run of `mode` naming `agent` is refused here, or nil.
    /// `ticketless`: a work run with a prompt in place of an issue.
    public func refusal(agent: String, mode: MachineDispatchMode, ticketless: Bool) -> Refusal? {
        guard allowed.isEmpty || allowed.contains(agent) else { return .notAllowed }
        switch mode {
        case .manager: return nil
        case .review: return .reviewNamesAgent
        case .work, .explore:
            // `work-on-issue` starts the agent the machine is configured
            // for, and `spawn-child` starts Claude Code; a run can't pick
            // another.
            let configured = mode == .work && ticketless ? AgentKind.claudeCode.rawValue : workAgent
            return agent == configured ? nil : .notStartedHere(configured)
        }
    }
}

/// This machine's dispatch opt-in (crow#1824), as `crow machine dispatch
/// enable` writes it into `machine.json`.
///
/// Off by default: a machine with no settings, or with `enabled` false, lists
/// and claims nothing. Every list is an allowlist: a run for a workspace,
/// mode or agent outside it is refused, whatever Corveil allowed.
public struct MachineDispatchSettings: Codable, Sendable, Equatable {
    /// The defaults `enable` uses when a flag is left out.
    public static let defaultMaxConcurrent = 2
    public static let defaultPerHour = 6
    /// The bounds `enable` accepts.
    public static let maxConcurrentRange = 1...10
    public static let perHourRange = 1...60

    public var enabled: Bool
    /// The workspaces a run may name, by name.
    public var workspaces: [String]
    /// The modes a run may ask for (the CLI's `--kinds`).
    public var kinds: [MachineDispatchMode]
    /// The agent kinds a run may name. Empty: any agent installed here.
    public var agents: [String]
    /// How many dispatched sessions may be starting at once. A run over it
    /// waits for the next poll.
    public var maxConcurrent: Int
    /// How many dispatched sessions may start in any hour.
    public var perHour: Int
    /// Ask in the Inbox before every run, even the owner's own `interactive`
    /// ones. Off: only a run from another source asks.
    public var requireApproval: Bool
    /// When `enable` or `disable` last wrote these.
    public var updatedAt: Date?

    public init(
        enabled: Bool,
        workspaces: [String],
        kinds: [MachineDispatchMode],
        agents: [String] = [],
        maxConcurrent: Int = MachineDispatchSettings.defaultMaxConcurrent,
        perHour: Int = MachineDispatchSettings.defaultPerHour,
        requireApproval: Bool = false,
        updatedAt: Date? = nil
    ) {
        self.enabled = enabled
        self.workspaces = workspaces
        self.kinds = kinds
        self.agents = agents
        self.maxConcurrent = maxConcurrent
        self.perHour = perHour
        self.requireApproval = requireApproval
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case enabled, workspaces, kinds, agents
        case maxConcurrent = "max_concurrent"
        case perHour = "per_hour"
        case requireApproval = "require_approval"
        case updatedAt = "updated_at"
    }

    /// Tolerant: a field of the wrong type reads as its default, and an
    /// unknown mode is dropped, so one bad value can't turn a stored opt-in
    /// into an unreadable `machine.json`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? nil ?? false
        workspaces = (try? c.decodeIfPresent([String].self, forKey: .workspaces)) ?? nil ?? []
        let rawKinds = (try? c.decodeIfPresent([String].self, forKey: .kinds)) ?? nil ?? []
        kinds = rawKinds.compactMap(MachineDispatchMode.init(rawValue:))
        agents = (try? c.decodeIfPresent([String].self, forKey: .agents)) ?? nil ?? []
        maxConcurrent = (try? c.decodeIfPresent(Int.self, forKey: .maxConcurrent)) ?? nil
            ?? Self.defaultMaxConcurrent
        perHour = (try? c.decodeIfPresent(Int.self, forKey: .perHour)) ?? nil ?? Self.defaultPerHour
        requireApproval = (try? c.decodeIfPresent(Bool.self, forKey: .requireApproval)) ?? nil ?? false
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? nil
    }

    /// Why `enable`'s arguments can't be saved.
    public enum Problem: Error, Equatable, CustomStringConvertible {
        case noWorkspaces
        case noKinds
        case unknownKind(String)
        case badName(String)
        case maxConcurrent(Int)
        case perHour(Int)

        public var description: String {
            switch self {
            case .noWorkspaces:
                return "name at least one workspace (--workspaces a,b)"
            case .noKinds:
                return "name at least one kind (--kinds work,explore,review,manager)"
            case .unknownKind(let raw):
                return "unknown kind \"\(raw.prefix(40))\": use work, explore, review or manager"
            case .badName(let raw):
                return "\"\(raw.prefix(40))\" isn't a workspace or agent name: no commas or control characters, "
                    + "at most \(MachineHeartbeat.maxWorkspaceNameBytes) bytes"
            case .maxConcurrent(let n):
                return "--max-concurrent must be \(MachineDispatchSettings.maxConcurrentRange.lowerBound)"
                    + "–\(MachineDispatchSettings.maxConcurrentRange.upperBound), not \(n)"
            case .perHour(let n):
                return "--per-hour must be \(MachineDispatchSettings.perHourRange.lowerBound)"
                    + "–\(MachineDispatchSettings.perHourRange.upperBound), not \(n)"
            }
        }
    }

    /// Settings from `enable`'s arguments: lists trimmed, deduplicated and
    /// sorted, every name checked the way Corveil checks a cap (no comma, a
    /// bounded length). Throws ``Problem`` for anything it can't save.
    public static func enabling(
        workspaces: [String], kinds: [String], agents: [String] = [],
        maxConcurrent: Int? = nil, perHour: Int? = nil, requireApproval: Bool = false, now: Date = Date()
    ) throws -> MachineDispatchSettings {
        let ws = try names(workspaces, maxBytes: MachineHeartbeat.maxWorkspaceNameBytes)
        guard !ws.isEmpty else { throw Problem.noWorkspaces }
        var modes: Set<MachineDispatchMode> = []
        for raw in kinds {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty else { continue }
            guard let mode = MachineDispatchMode(rawValue: trimmed) else { throw Problem.unknownKind(raw) }
            modes.insert(mode)
        }
        guard !modes.isEmpty else { throw Problem.noKinds }
        let concurrent = maxConcurrent ?? defaultMaxConcurrent
        guard maxConcurrentRange.contains(concurrent) else { throw Problem.maxConcurrent(concurrent) }
        let hourly = perHour ?? defaultPerHour
        guard perHourRange.contains(hourly) else { throw Problem.perHour(hourly) }
        return MachineDispatchSettings(
            enabled: true, workspaces: ws, kinds: modes.sorted(),
            agents: try names(agents, maxBytes: MachineHeartbeat.maxAgentKindBytes),
            maxConcurrent: concurrent, perHour: hourly, requireApproval: requireApproval, updatedAt: now)
    }

    private static func names(_ raw: [String], maxBytes: Int) throws -> [String] {
        var out: Set<String> = []
        for value in raw {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard !trimmed.contains(","), trimmed.utf8.count <= maxBytes,
                  !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { throw Problem.badName(value) }
            out.insert(trimmed)
        }
        return out.sorted()
    }

    /// What the heartbeat tells Corveil this machine accepts: on or off, and
    /// the workspaces and kinds. No limits, agents or approval rule: those
    /// are this machine's business.
    public var advert: MachineHeartbeatBody.Capabilities.Dispatch {
        .init(enabled: enabled, workspaces: enabled ? workspaces : [], kinds: enabled ? kinds.map(\.rawValue) : [])
    }
}
