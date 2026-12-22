import Foundation

/// The SDK runtime flag (#1614): a global opt-in, then a runtime per session
/// kind. Off by default. While off, every new session runs in a terminal,
/// whatever `byKind` says.
///
/// Separate from ``ChatViewSettings``: the Chat view is presentational (how a
/// terminal session's transcript is shown), while this decides how the agent
/// itself runs. The two are switched independently.
///
/// Read and written by `crow agents list` / `crow agents set --sdk-runtime
/// --work-runtime --job-runtime --sdk-continue-after-restart
/// --sdk-prompt-suggestions`. Settings → General's Agent group edits all but
/// `continueAfterRestart`.
public struct SDKRuntimeSettings: Codable, Sendable, Equatable {
    /// The global opt-in. While false, ``runtime(for:)`` is `.terminal` for
    /// every kind.
    public var enabled: Bool
    /// The runtime new sessions of each kind get while ``enabled`` is on, keyed
    /// by `SessionKind.rawValue` (a `String` key so JSON encodes an object, as
    /// `AppConfig.agentsByKind` does). An absent kind means `.terminal`.
    public var byKind: [String: AgentRuntime]
    /// Whether recovery (crow#1625) asks the agent to continue a turn its
    /// runner's exit cut short, once it resumes the conversation. On by
    /// default; off, the session waits for the operator's next message.
    public var continueAfterRestart: Bool
    /// Whether an SDK session's runner asks Claude Code for a suggested next
    /// message after each turn (crow#1734), shown as ghost text in the SDK
    /// view's composer. On by default; each suggestion is a small extra model
    /// call. Read when a runner starts, so a change applies to runners started
    /// after it.
    public var promptSuggestions: Bool

    /// Session kinds that may run on the SDK in this release. `agents-set`
    /// rejects the others, and ``runtime(for:)`` resolves them to `.terminal`
    /// even when a hand-edited config names them. Scheduled jobs joined in
    /// #1633, Managers in #1634, and reviews in #1635 (their runner loads
    /// none of the PR author's `.claude/` config).
    public static let supportedKinds: Set<SessionKind> = [.work, .review, .job, .manager]

    /// The supported kinds, in words, for a refusal.
    public static let supportedKindsDescription = "work sessions, reviews, scheduled jobs and Managers"

    /// The agents that may run on the SDK, each with the session kinds it
    /// runs there (crow#1872). Claude Code runs every supported kind. Codex
    /// runs work sessions only: its Managers, jobs and reviews join in
    /// crow#1875. A kind missing here keeps that agent in a terminal, even
    /// when a hand-edited config names the SDK for it.
    public static let supportedAgentKinds: [AgentKind: Set<SessionKind>] = [
        .claudeCode: supportedKinds,
        .codex: [.work],
    ]

    /// The agents the SDK runtime runs, in words, for a refusal.
    public static let supportedAgentsDescription = "Claude Code and Codex"

    /// Whether a session of `kind` on `agent` may run on the SDK runtime: the
    /// one predicate the create paths, the supervisor's start gate and the
    /// CLI share (crow#1872). Whether this host and this runner build can
    /// start the agent is the supervisor's check, made at start.
    public static func supports(agent: AgentKind, kind: SessionKind) -> Bool {
        supportedAgentKinds[agent]?.contains(kind) ?? false
    }


    public init(
        enabled: Bool = false, byKind: [String: AgentRuntime] = [:], continueAfterRestart: Bool = true,
        promptSuggestions: Bool = true
    ) {
        self.enabled = enabled
        self.byKind = byKind
        self.continueAfterRestart = continueAfterRestart
        self.promptSuggestions = promptSuggestions
    }

    /// The runtime a new session of `kind` gets. `.terminal` while the flag is
    /// off or the kind isn't supported yet; otherwise the configured runtime,
    /// falling back to `.terminal`.
    public func runtime(for kind: SessionKind) -> AgentRuntime {
        guard enabled, Self.supportedKinds.contains(kind) else { return .terminal }
        return byKind[kind.rawValue] ?? .terminal
    }

    /// Why a new session can't run on the SDK runtime it asked for (#1622).
    public enum Refusal: Error, LocalizedError, Equatable, Sendable {
        case flagOff
        case unsupportedKind(SessionKind)
        case unsupportedAgent(AgentKind)
        /// An agent the SDK runs, but not for this kind of session yet
        /// (crow#1872): a Codex review, job or Manager.
        case unsupportedAgentKind(AgentKind, SessionKind)
        /// An agent this Crow's runner doesn't start (crow#1872): the runner
        /// bundle's harness list, from `versions.json`, doesn't name it.
        case runnerLacksHarness(AgentRuntimeHarness, runs: [String])

        public var errorDescription: String? {
            switch self {
            case .flagOff:
                "The SDK runtime is off: crow agents set --sdk-runtime true"
            case .unsupportedKind(let kind):
                "The SDK runtime runs \(SDKRuntimeSettings.supportedKindsDescription) only in this release, not \(kind.rawValue) sessions."
            case .unsupportedAgent(let agent):
                "The SDK runtime runs \(SDKRuntimeSettings.supportedAgentsDescription) only; this session's agent is \(agent.rawValue)."
            case .unsupportedAgentKind(let agent, let kind):
                "The SDK runtime runs \(agent.rawValue) for \(Self.kinds(agent)) only in this release, not \(kind.rawValue) sessions."
            case .runnerLacksHarness(let harness, let runs):
                AgentRuntimeHarness.runnerRefusal(harness, runs: runs)
                    + " Create the session with --runtime terminal."
            }
        }

        private static func kinds(_ agent: AgentKind) -> String {
            let kinds = SDKRuntimeSettings.supportedAgentKinds[agent] ?? []
            return kinds == [.work] ? "work sessions" : kinds.map(\.rawValue).sorted().joined(separator: ", ")
        }
    }

    /// Why a session of `kind` on `agent` can't run on the SDK runtime, nil
    /// when ``supports(agent:kind:)`` admits it.
    public static func refusal(agent: AgentKind, kind: SessionKind) -> Refusal? {
        guard !supports(agent: agent, kind: kind) else { return nil }
        if !supportedKinds.contains(kind) { return .unsupportedKind(kind) }
        if supportedAgentKinds[agent] == nil { return .unsupportedAgent(agent) }
        return .unsupportedAgentKind(agent, kind)
    }

    /// The runtime a new session gets (#1622). An explicit `requested` value
    /// wins, and an explicit `.sdk` the session can't use is refused rather
    /// than quietly turned into a terminal session. With none, the configured
    /// default for `kind` applies, but only for an agent the SDK runs for
    /// that kind (``supports(agent:kind:)``: Claude Code, or Codex for a work
    /// session, crow#1872): a config default never fails a create, so a
    /// session on any other agent gets `.terminal`.
    ///
    /// `runnerHarnesses`, the harnesses this Crow's runner bundle starts
    /// (`versions.json`), holds the SDK back from an agent the runner can't
    /// start yet, so a configured default never moves a session off a
    /// terminal that works (crow#1872: Codex, until its runner lands). Nil
    /// skips that check; a caller that creates only Claude Code sessions
    /// passes none, since every runner starts Claude.
    public func newSessionRuntime(
        requested: AgentRuntime?, kind: SessionKind, agent: AgentKind, runnerHarnesses: [String]? = nil
    ) throws -> AgentRuntime {
        let runnerLacks: Refusal? = runnerHarnesses.flatMap { runs in
            guard let harness = AgentRuntimeHarness(agent: agent), !runs.contains(harness.rawValue) else { return nil }
            return .runnerLacksHarness(harness, runs: runs)
        }
        switch requested {
        case .terminal:
            return .terminal
        case .sdk:
            guard enabled else { throw Refusal.flagOff }
            if let refusal = Self.refusal(agent: agent, kind: kind) { throw refusal }
            if let runnerLacks { throw runnerLacks }
            return .sdk
        case nil:
            guard Self.supports(agent: agent, kind: kind), runnerLacks == nil else { return .terminal }
            return runtime(for: kind)
        }
    }

    /// Tolerant: a hand-edited config must never fail to load. A wrong-typed
    /// `enabled` reads as off. In `byKind`, an entry whose key isn't a session
    /// kind or whose value isn't a known runtime is dropped, which for a runtime
    /// means `.terminal` anyway. A wrong-typed `byKind` reads as empty. An
    /// absent or wrong-typed `continueAfterRestart` or `promptSuggestions` reads
    /// as on, its default.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        var byKind: [String: AgentRuntime] = [:]
        if let map = try? c.nestedContainer(keyedBy: AnyKey.self, forKey: .byKind) {
            for key in map.allKeys where SessionKind(rawValue: key.stringValue) != nil {
                guard let raw = try? map.decode(String.self, forKey: key),
                      let runtime = AgentRuntime(rawValue: raw) else { continue }
                byKind[key.stringValue] = runtime
            }
        }
        self.byKind = byKind
        continueAfterRestart = (try? c.decodeIfPresent(Bool.self, forKey: .continueAfterRestart)) ?? true
        promptSuggestions = (try? c.decodeIfPresent(Bool.self, forKey: .promptSuggestions)) ?? true
    }

    enum CodingKeys: String, CodingKey { case enabled, byKind, continueAfterRestart, promptSuggestions }

    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

extension AgentRuntimeHarness {
    /// The SDK runtime harness that runs `agent` (crow#1872): `claude` for
    /// Claude Code, `codex` for Codex. Nil for an agent the runtime doesn't run.
    public init?(agent: AgentKind) {
        switch agent {
        case .claudeCode: self = .claude
        case .codex: self = .codex
        default: return nil
        }
    }
}
