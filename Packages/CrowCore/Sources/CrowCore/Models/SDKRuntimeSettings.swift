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

        public var errorDescription: String? {
            switch self {
            case .flagOff:
                "The SDK runtime is off: crow agents set --sdk-runtime true"
            case .unsupportedKind(let kind):
                "The SDK runtime runs \(SDKRuntimeSettings.supportedKindsDescription) only in this release, not \(kind.rawValue) sessions."
            case .unsupportedAgent(let agent):
                "The SDK runtime runs Claude Code only; this session's agent is \(agent.rawValue)."
            }
        }
    }

    /// The runtime a new session gets (#1622). An explicit `requested` value
    /// wins, and an explicit `.sdk` the session can't use is refused rather
    /// than quietly turned into a terminal session. With none, the configured
    /// default for `kind` applies, but only for Claude Code: a config default
    /// never fails a create, so a session on any other agent gets `.terminal`.
    public func newSessionRuntime(
        requested: AgentRuntime?, kind: SessionKind, agent: AgentKind
    ) throws -> AgentRuntime {
        switch requested {
        case .terminal:
            return .terminal
        case .sdk:
            guard enabled else { throw Refusal.flagOff }
            guard Self.supportedKinds.contains(kind) else { throw Refusal.unsupportedKind(kind) }
            guard agent == .claudeCode else { throw Refusal.unsupportedAgent(agent) }
            return .sdk
        case nil:
            return agent == .claudeCode ? runtime(for: kind) : .terminal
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
