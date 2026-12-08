import Foundation

/// How a session's coding agent runs (SDK runtime epic, #1612).
///
/// - `terminal`: the agent CLI runs in a tmux-backed terminal, as every session
///   always has.
/// - `sdk`: the agent runs through the Agent SDK sidecar instead of a terminal.
///   Only reachable while `AppConfig.sdkRuntime.enabled` is on; nothing writes
///   it to a session yet (#1622, #1624).
///
/// Decoding is tolerant: an unknown or wrong-typed value reads as `.terminal`,
/// so a `sessions.json` or `config.json` written by a newer build (or edited by
/// hand) never fails to load and never silently lands a session on the SDK.
public enum AgentRuntime: String, Codable, Sendable, CaseIterable {
    case terminal
    case sdk

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try? container.decode(String.self)
        self = raw.flatMap(AgentRuntime.init(rawValue:)) ?? .terminal
    }
}
