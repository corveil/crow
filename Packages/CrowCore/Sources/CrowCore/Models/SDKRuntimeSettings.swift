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
/// --sdk-prompt-suggestions --opencode-jobs-without-asking
/// --opencode-managers-without-asking`. Settings → Experimental edits all but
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
    /// Whether OpenCode's scheduled jobs on the SDK runtime run without asking
    /// (crow#2039, ADR 0050). Off by default. OpenCode has no sandbox and no
    /// reviewer, so nothing else holds such a job back: this is the operator's
    /// own choice, and `jobsAutoPermissionMode` doesn't make it for them.
    public var openCodeJobsWithoutAsking: Bool
    /// The same for OpenCode's Managers, which `managerAutoPermissionMode`
    /// doesn't turn on either.
    public var openCodeManagersWithoutAsking: Bool

    /// Session kinds that may run on the SDK in this release. `agents-set`
    /// rejects the others, and ``runtime(for:)`` resolves them to `.terminal`
    /// even when a hand-edited config names them. Scheduled jobs joined in
    /// #1633, Managers in #1634, and reviews in #1635 (their runner loads
    /// none of the PR author's `.claude/` config).
    public static let supportedKinds: Set<SessionKind> = [.work, .review, .job, .manager]

    /// The supported kinds, in words, for a refusal.
    public static let supportedKindsDescription = "work sessions, reviews, scheduled jobs and Managers"

    /// The agents that may run on the SDK, each with the session kinds it
    /// runs there (crow#1872). The first three run every supported kind: Codex work
    /// sessions joined in crow#1872, and its Managers, jobs and reviews in
    /// crow#1875; OpenCode's work sessions in crow#2037, and its reviews, jobs
    /// and Managers in crow#2039. Grok Build runs work sessions only
    /// (crow#2042), and so does Antigravity (crow#2044); their other kinds stay in a terminal. A review's runner loads none of the clone's
    /// config, whichever agent it is. A kind missing here keeps that agent in
    /// a terminal, even when a hand-edited config names the SDK for it.
    public static let supportedAgentKinds: [AgentKind: Set<SessionKind>] = [
        .claudeCode: supportedKinds,
        .codex: supportedKinds,
        .openCode: supportedKinds,
        .grok: [.work],
        .antigravity: [.work],
    ]

    /// The agents the SDK runtime runs, in words, for a refusal.
    public static let supportedAgentsDescription = "Claude Code, Codex, OpenCode, Grok Build and Antigravity"

    /// Whether a session of `kind` on `agent` may run on the SDK runtime: the
    /// one predicate the create paths, the supervisor's start gate and the
    /// CLI share (crow#1872). Whether this host and this runner build can
    /// start the agent is the supervisor's check, made at start.
    public static func supports(agent: AgentKind, kind: SessionKind) -> Bool {
        supportedAgentKinds[agent]?.contains(kind) ?? false
    }

    /// Whether a session of `kind` on `agent` runs without asking because the
    /// operator chose that for its kind (crow#2039): OpenCode's jobs and
    /// Managers, each with its own setting. Never a review, which works on
    /// someone else's code, nor a work session, nor another agent, whose Auto
    /// has a sandbox or a reviewer behind it.
    public func runsWithoutAsking(agent: AgentKind, kind: SessionKind) -> Bool {
        guard agent == .openCode else { return false }
        switch kind {
        case .job: return openCodeJobsWithoutAsking
        case .manager: return openCodeManagersWithoutAsking
        default: return false
        }
    }

    public init(
        enabled: Bool = false, byKind: [String: AgentRuntime] = [:], continueAfterRestart: Bool = true,
        promptSuggestions: Bool = true, openCodeJobsWithoutAsking: Bool = false,
        openCodeManagersWithoutAsking: Bool = false
    ) {
        self.enabled = enabled
        self.byKind = byKind
        self.continueAfterRestart = continueAfterRestart
        self.promptSuggestions = promptSuggestions
        self.openCodeJobsWithoutAsking = openCodeJobsWithoutAsking
        self.openCodeManagersWithoutAsking = openCodeManagersWithoutAsking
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
        /// An agent the SDK runs, but not for this kind of session
        /// (crow#1872): Grok Build's and Antigravity's reviews, jobs and Managers.
        case unsupportedAgentKind(AgentKind, SessionKind)
        /// An agent this host can't start on the SDK now, of those
        /// ``needsHostCheck(agent:)`` names (each but Claude Code): the runner
        /// doesn't start it, or its binary fails the host check. `problems`
        /// is the host check's reason; empty when no check has run.
        case hostCantStart(AgentRuntimeHarness, problems: [String])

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
            case .hostCantStart(let harness, let problems):
                "The SDK runtime can't start \(harness.rawValue) here: "
                    + (problems.isEmpty ? "this Crow hasn't checked its host yet." : problems.joined(separator: " "))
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
    /// that kind (``supports(agent:kind:)``): a config default never fails a
    /// create, so any other session gets `.terminal`.
    ///
    /// `host`, this host's runtime check (`crow agents runtime-status`),
    /// holds back an agent that ``needsHostCheck(agent:)`` names unless the
    /// host can start it on the SDK (``AgentRuntimeStatus/ready(for:)``: the
    /// bundle's runner starts it and its binary passes). Otherwise the default
    /// leaves the session in a terminal, and an explicit `.sdk` is refused
    /// with the host's reason. So a configured default never moves a Codex
    /// session off a terminal that works onto a runtime it can't start or
    /// leave (crow#1872). No `host` (no check has run) holds it back too, so
    /// crowd's default paths wait for the first check before they ask
    /// (`SessionService.sdkHost(forDefault:agent:)`, crow#1875).
    public func newSessionRuntime(
        requested: AgentRuntime?, kind: SessionKind, agent: AgentKind, host: AgentRuntimeStatus? = nil
    ) throws -> AgentRuntime {
        let hostRefusal = Self.hostRefusal(agent: agent, host: host)
        switch requested {
        case .terminal:
            return .terminal
        case .sdk:
            guard enabled else { throw Refusal.flagOff }
            if let refusal = Self.refusal(agent: agent, kind: kind) { throw refusal }
            if let hostRefusal { throw hostRefusal }
            return .sdk
        case nil:
            guard Self.supports(agent: agent, kind: kind), hostRefusal == nil else { return .terminal }
            return runtime(for: kind)
        }
    }

    /// Why ``newSessionRuntime(requested:kind:agent:host:)`` holds back an
    /// agent that ``needsHostCheck(agent:)`` names: `host` doesn't say this
    /// host can start it on the SDK. Nil for any other agent, or when it can.
    static func hostRefusal(agent: AgentKind, host: AgentRuntimeStatus?) -> Refusal? {
        guard needsHostCheck(agent: agent), let harness = AgentRuntimeHarness(agent: agent),
              host?.ready(for: harness) != true else { return nil }
        return .hostCantStart(harness, problems: host?.problems(for: harness) ?? [])
    }

    /// Why the configured default for `kind` names the SDK, yet a new session
    /// on `agent` gets a terminal: this host's check holds `agent` back
    /// (crow#1875). For the log, since a default never fails a create and
    /// nothing else would say so. Nil when the default isn't the SDK, or the
    /// host can start `agent` there.
    public func heldBackDefaultReason(kind: SessionKind, agent: AgentKind, host: AgentRuntimeStatus?) -> String? {
        guard Self.supports(agent: agent, kind: kind), runtime(for: kind) == .sdk,
              case .hostCantStart(let harness, let problems)? = Self.hostRefusal(agent: agent, host: host)
        else { return nil }
        let why = problems.isEmpty ? "Crow hasn't checked its host" : problems.joined(separator: " ")
        return "the SDK runtime can't start \(harness.rawValue) on this host (\(why)), so it gets a terminal"
    }

    /// Whether a new session on `agent` takes the SDK only when this host can
    /// start it there (``newSessionRuntime(requested:kind:agent:host:)``'s
    /// `host`). Codex: `set-runtime` moves a Codex work session back to the
    /// terminal on its thread (crow#1874), but a session whose runner never
    /// started has no thread to move, so a host that can't run Codex's
    /// app-server keeps new Codex sessions on the terminal. OpenCode: its
    /// session never moves to a terminal (crow#2039), so one that can't start
    /// here has nowhere to go. Grok Build and Antigravity: the same. Claude Code
    /// isn't held back: its start says what the host lacks, and
    /// `crow set-runtime terminal` moves it back.
    public static func needsHostCheck(agent: AgentKind) -> Bool {
        guard let harness = AgentRuntimeHarness(agent: agent) else { return false }
        return harness != .claude
    }

    /// Tolerant: a hand-edited config must never fail to load. A wrong-typed
    /// `enabled` reads as off. In `byKind`, an entry whose key isn't a session
    /// kind or whose value isn't a known runtime is dropped, which for a runtime
    /// means `.terminal` anyway. A wrong-typed `byKind` reads as empty. An
    /// absent or wrong-typed `continueAfterRestart` or `promptSuggestions` reads
    /// as on, its default, and an `openCode…WithoutAsking` as off, its own.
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
        openCodeJobsWithoutAsking = (try? c.decodeIfPresent(Bool.self, forKey: .openCodeJobsWithoutAsking)) ?? false
        openCodeManagersWithoutAsking =
            (try? c.decodeIfPresent(Bool.self, forKey: .openCodeManagersWithoutAsking)) ?? false
    }

    enum CodingKeys: String, CodingKey {
        case enabled, byKind, continueAfterRestart, promptSuggestions
        case openCodeJobsWithoutAsking, openCodeManagersWithoutAsking
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

extension AgentRuntimeHarness {
    /// The SDK runtime harness that runs `agent` (crow#1872): `claude` for
    /// Claude Code, `codex` for Codex, `opencode` for OpenCode, `grok` for
    /// Grok Build, `antigravity` for Antigravity. Nil for an agent the runtime doesn't run.
    public init?(agent: AgentKind) {
        switch agent {
        case .claudeCode: self = .claude
        case .codex: self = .codex
        case .openCode: self = .opencode
        case .grok: self = .grok
        case .antigravity: self = .antigravity
        default: return nil
        }
    }
}
