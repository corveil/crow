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
/// --work-runtime --sdk-continue-after-restart`. Settings → General's Agent
/// group edits the first two.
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

    /// Session kinds that may run on the SDK in this release. `agents-set`
    /// rejects the others, and ``runtime(for:)`` resolves them to `.terminal`
    /// even when a hand-edited config names them. Review, job and Manager
    /// sessions are added by #1633, #1634 and #1635.
    public static let supportedKinds: Set<SessionKind> = [.work]

    public init(enabled: Bool = false, byKind: [String: AgentRuntime] = [:], continueAfterRestart: Bool = true) {
        self.enabled = enabled
        self.byKind = byKind
        self.continueAfterRestart = continueAfterRestart
    }

    /// The runtime a new session of `kind` gets. `.terminal` while the flag is
    /// off or the kind isn't supported yet; otherwise the configured runtime,
    /// falling back to `.terminal`.
    public func runtime(for kind: SessionKind) -> AgentRuntime {
        guard enabled, Self.supportedKinds.contains(kind) else { return .terminal }
        return byKind[kind.rawValue] ?? .terminal
    }

    /// Tolerant: a hand-edited config must never fail to load. A wrong-typed
    /// `enabled` reads as off. In `byKind`, an entry whose key isn't a session
    /// kind or whose value isn't a known runtime is dropped, which for a runtime
    /// means `.terminal` anyway. A wrong-typed `byKind` reads as empty. An
    /// absent or wrong-typed `continueAfterRestart` reads as on, its default.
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
    }

    enum CodingKeys: String, CodingKey { case enabled, byKind, continueAfterRestart }

    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}
