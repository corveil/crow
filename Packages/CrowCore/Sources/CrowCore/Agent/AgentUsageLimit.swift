import Foundation

/// A coding agent that stopped because its account hit a usage limit
/// (CROW-1541).
///
/// Codex ends the turn with "You've hit your usage limit … try again at
/// 12:19 PM" and fires no `Stop` hook, so the card used to keep whatever state
/// it had (often Done). Worse, a prompt pasted while the limit lasts is lost:
/// the first one lands in Codex's "Approaching rate limits" picker, whose
/// default answer switches the model, and later ones fail the same way the
/// first turn did. Crow records the limit here, shows it on the card instead
/// of the hook state, and holds automated prompts until ``resetsAt``.
///
/// Set by the engine's usage-limit monitor, cleared when the agent starts a
/// new turn (``clearingHookEvents``, or a newer turn in the transcript) or
/// when ``resetsAt`` passes. A relaunch keeps it: the account is still limited.
public struct AgentUsageLimit: Codable, Sendable, Equatable {
    /// Where the limit was read from.
    public enum Source: String, Codable, Sendable {
        /// The harness's own transcript (Codex's rollout JSONL): a structured
        /// error code and, when Codex has one, the window's exact reset time.
        case transcript
        /// The agent's pane, anchored to the harness's banner. Used only when
        /// the transcript can't be found.
        case pane
        /// An SDK-runtime session's own events: its latest run failed with a
        /// usage limit and said when it resets (#1621, the session's agent
        /// state), or its runner sent a usage-limit notice or failed a turn at
        /// the limit (crow#1623, the runner board, which holds Crow's prompts).
        case runtime
    }

    /// When the limit was hit: the transcript event's timestamp, or the first
    /// time the banner was seen in the pane.
    public var detectedAt: Date
    /// When the limit lifts, or nil when Crow could not read a time (Codex's
    /// "try again later", or a message that didn't parse).
    public var resetsAt: Date?
    /// The harness's own message, for logs and tooltips.
    public var message: String?
    public var source: Source
    /// The harness turn that hit the limit, when known. Keeps a re-read of the
    /// same turn from looking like a new limit.
    public var turnID: String?

    public init(
        detectedAt: Date,
        resetsAt: Date? = nil,
        message: String? = nil,
        source: Source,
        turnID: String? = nil
    ) {
        self.detectedAt = detectedAt
        self.resetsAt = resetsAt
        self.message = message
        self.source = source
        self.turnID = turnID
    }

    /// Whether the limit has lifted by `now`. Always false without a reset
    /// time: that case is rechecked on a backoff instead.
    public func hasReset(at now: Date) -> Bool {
        guard let resetsAt else { return false }
        return now >= resetsAt
    }

    /// The same limit, read again: same turn and source. A re-read keeps the
    /// first reading, so a pane banner's time is never re-anchored to a later
    /// observation.
    public func isSameLimit(as other: AgentUsageLimit) -> Bool {
        source == other.source && turnID == other.turnID && message == other.message
    }

    /// Hook events that prove the agent started a new turn, so the limit is
    /// over even before ``resetsAt``. If that turn hits the limit too, the
    /// monitor reads it again within a tick. `SessionStart` (a relaunch or
    /// resume), `Stop` and a late async `PostToolUse` prove nothing about the
    /// account's limit, so they leave it set.
    public static let clearingHookEvents: Set<String> = [
        "UserPromptSubmit", "PreToolUse",
    ]
}
