import CrowCore
import CrowIPC
import Foundation

/// Which agent a new session runs, and its model, effort and permission mode
/// (crow#1988): what the New box's one options control sends. `spawn-child`,
/// `start-work`, `work-on-issue`, `new-session` and `create-manager` read the
/// same four params, so a session starts the same way whichever makes it.
///
/// Every field is optional; one left out keeps the default the verb had. The
/// model, effort and mode belong to the SDK runtime (`set-agent-options` later
/// changes them there), so a session that would run in a terminal refuses them
/// rather than drop them.
public struct AgentStartChoice: Equatable, Sendable {
    public var agent: AgentKind?
    public var model: String?
    public var effort: String?
    public var permissionMode: String?

    public static let paramKeys = ["agent_kind", "model", "effort", "permission_mode"]

    /// The modes a session may be started in: the composer's, and plan, which
    /// is what a work session starts in by default. `withoutAsking` is the
    /// operator's choice for an OpenCode Manager (crow#2039), which adds auto.
    public static func startModes(for agent: AgentKind, withoutAsking: Bool = false) -> [String] {
        let modes = AgentRuntimePermissionMode.modes(for: agent, withoutAsking: withoutAsking)
        return (["plan"] + AgentComposerOptions.pickerModes).filter(modes.contains)
    }

    public init(
        agent: AgentKind? = nil, model: String? = nil, effort: String? = nil, permissionMode: String? = nil
    ) {
        self.agent = agent
        self.model = model
        self.effort = effort
        self.permissionMode = permissionMode
    }

    /// Why a choice can't be used. The message is for the person who made it.
    public struct Invalid: Error, LocalizedError, Equatable, Sendable {
        public var message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    /// The four params. A blank value, or `default` for the model or effort,
    /// is none chosen.
    public init(params: [String: JSONValue]) throws {
        func field(_ key: String) throws -> String? {
            guard let raw = params[key], raw != .null else { return nil }
            guard let text = raw.stringValue else { throw Invalid("\(key) must be a string") }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count <= 200, !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw Invalid("\(key) must be at most 200 characters, with no control characters")
            }
            // A value that starts with a dash would read as a flag where
            // `setup.sh` passes it on.
            guard !trimmed.hasPrefix("-") else { throw Invalid("\(key) can't start with a dash") }
            return trimmed.isEmpty ? nil : trimmed
        }
        func choice(_ key: String) throws -> String? {
            guard let value = try field(key) else { return nil }
            return value.lowercased() == AgentComposerOptions.defaultChoice ? nil : value
        }
        self.init(
            agent: try field("agent_kind").map { AgentKind(rawValue: $0) }, model: try choice("model"),
            effort: try choice("effort"), permissionMode: try field("permission_mode"))
    }

    /// Whether it sets anything only the SDK runtime takes.
    public var setsRuntimeOptions: Bool { model != nil || effort != nil || permissionMode != nil }

    public var isEmpty: Bool { agent == nil && !setsRuntimeOptions }

    /// Refuses an agent this machine can't start, for a verb that would
    /// otherwise run the configured one in its place or fail halfway. `kinds`
    /// are the ones the verb starts, when that isn't all of them.
    public func checkAgent(in registry: AgentRegistry = .shared, among kinds: [AgentKind]? = nil) throws {
        guard let agent else { return }
        let listings = registry.agentListings().filter { kinds?.contains($0.kind) ?? true }
        let usable = listings.filter(\.available).map(\.kind)
        guard !usable.contains(agent) else { return }
        if let missing = listings.first(where: { $0.kind == agent }) {
            throw Invalid("\(missing.displayName) isn't installed on this machine: `\(missing.binary)` isn't on PATH.")
        }
        let names = usable.map(\.rawValue).sorted().joined(separator: ", ")
        throw Invalid(
            "\(agent.rawValue) isn't an agent this can start." + (names.isEmpty ? "" : " Use one of: \(names)."))
    }

    /// Checks the choice against the agent and runtime the session gets.
    /// Models aren't checked: only a running session's own list says which it
    /// takes (`set-agent-options`).
    public func check(agent resolved: AgentKind, runtime: AgentRuntime, withoutAsking: Bool = false) throws {
        guard setsRuntimeOptions else { return }
        guard runtime == .sdk else {
            throw Invalid(
                "model, effort and permission_mode need the SDK runtime, and this session would run its agent "
                    + "in a terminal. Turn it on for this kind of session in Settings, or leave them out.")
        }
        let efforts = AgentComposerOptions.effortLevels(for: resolved)
        if let effort, let why = AgentComposerOptions.effortProblem(effort, agent: resolved) {
            throw Invalid(efforts.isEmpty ? why : "effort must be one of: \(efforts.joined(separator: ", ")), or default.")
        }
        let modes = Self.startModes(for: resolved, withoutAsking: withoutAsking)
        if let permissionMode, !modes.contains(permissionMode) {
            throw Invalid(
                "Unknown permission_mode \(permissionMode). "
                    + AgentRuntimePermissionMode.unknownMode(modes, asked: permissionMode, agent: resolved))
        }
    }

    /// Puts the choice on a session about to be created. Call after
    /// ``check(agent:runtime:)``.
    public func apply(to session: inout Session) {
        if model != nil || effort != nil { session.chooseAgentOptions(model: model, effort: effort) }
        if let permissionMode { session.agentPermissionMode = permissionMode }
    }

    /// The choice as `setup.sh` flags.
    var setupArguments: [String] {
        var args: [String] = []
        if let agent { args += ["--agent-kind", agent.rawValue] }
        if let model { args += ["--model", model] }
        if let effort { args += ["--effort", effort] }
        if let permissionMode { args += ["--permission-mode", permissionMode] }
        return args
    }

    /// How much a mode lets an agent do unasked, for a child's cap: a child
    /// never starts with more than its parent has.
    static func autonomy(of mode: String) -> Int {
        switch mode {
        case "plan": 0
        case "acceptEdits": 2
        case "auto": 3
        default: 1
        }
    }
}
