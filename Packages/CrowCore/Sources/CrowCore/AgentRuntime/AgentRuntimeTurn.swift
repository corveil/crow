import Foundation

/// Where a turn stands. A turn runs from the message that opened it to the
/// harness's result for it. The session's `run_status` is the status of its
/// active turn, else of its latest one.
public enum AgentRunStatus: AgentRuntimeOpenEnum {
    /// crowd accepted the message and is getting the runner ready.
    case preparing
    /// Waiting behind the turn already running.
    case queued
    /// Handed to the harness, which has not begun yet.
    case starting
    case running
    /// Blocked on the operator: an approval or a question is pending.
    case waiting
    case completed
    /// The operator interrupted it, or force-stopped its runner. A turn cut
    /// off because the runner crashed is `failed`, with `transport_error`,
    /// so a reader never takes a crash for the operator's own action.
    case interrupted
    /// It ended in an error, or its runner crashed before it ended; the
    /// turn's `failure` says which.
    case failed
    /// It never ran (for example, a queued message the operator withdrew).
    case cancelled
    case unknown(String)

    public static let knownCases: [AgentRunStatus] = [
        .preparing, .queued, .starting, .running, .waiting,
        .completed, .interrupted, .failed, .cancelled,
    ]

    public var rawValue: String {
        switch self {
        case .preparing: "preparing"
        case .queued: "queued"
        case .starting: "starting"
        case .running: "running"
        case .waiting: "waiting"
        case .completed: "completed"
        case .interrupted: "interrupted"
        case .failed: "failed"
        case .cancelled: "cancelled"
        case .unknown(let raw): raw
        }
    }

    /// True once the turn can no longer change.
    public var isTerminal: Bool {
        switch self {
        case .completed, .interrupted, .failed, .cancelled: true
        default: false
        }
    }
}

/// `turn.started`: the agent took a message and began a turn.
public struct AgentRuntimeTurnStarted: Sendable, Equatable, Codable {
    /// See `AgentRuntimeID.turn(userMessageUUID:harness:)`.
    public var turnID: String
    public var status: AgentRunStatus
    /// The `user_message` item that opened the turn.
    public var userItemID: String?
    /// `true` for an earlier turn read back from the harness's transcript
    /// (CROW-1686): it went before the session switched to the SDK runtime,
    /// `status` is already its final one, and nothing runs. Absent otherwise.
    public var imported: Bool?
    /// Why the agent began a turn of its own, when it knows: set only on a
    /// turn with no `user_item_id`.
    public var cause: AgentRuntimeTurnCause?

    public init(
        turnID: String, status: AgentRunStatus, userItemID: String? = nil, imported: Bool? = nil,
        cause: AgentRuntimeTurnCause? = nil
    ) {
        self.turnID = turnID
        self.status = status
        self.userItemID = userItemID
        self.imported = imported
        self.cause = cause
    }

    private enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case status
        case userItemID = "user_item_id"
        case imported
        case cause
    }
}

/// `turn.completed`: a turn ended. `status` is `completed`, `interrupted`,
/// `failed` or `cancelled`.
public struct AgentRuntimeTurnCompleted: Sendable, Equatable, Codable {
    public var turnID: String
    public var status: AgentRunStatus
    /// Why the turn failed. Present when `status` is `failed`.
    public var failure: AgentRuntimeFailure?
    public var usage: AgentRuntimeTurnUsage
    /// Wall time from the turn's start to its end.
    public var durationMs: Int
    /// What the harness says the turn cost, when it says.
    public var costUSD: Double?
    /// `true` for an earlier turn read back from the transcript (CROW-1686),
    /// as on its `turn.started`. Absent otherwise.
    public var imported: Bool?
    /// Why the agent began a turn of its own, as the harness's result says
    /// (crow#1695). It replaces the `cause` `turn.started` could only infer:
    /// confirms it, drops a task the result doesn't bear out, or says `other`
    /// when the result names something else. Absent when the result says
    /// nothing, and then the inferred cause stands. Set only on a turn with
    /// no `user_item_id`.
    public var cause: AgentRuntimeTurnCause?

    public init(
        turnID: String, status: AgentRunStatus, failure: AgentRuntimeFailure? = nil,
        usage: AgentRuntimeTurnUsage, durationMs: Int, costUSD: Double? = nil, imported: Bool? = nil,
        cause: AgentRuntimeTurnCause? = nil
    ) {
        self.turnID = turnID
        self.status = status
        self.failure = failure
        self.usage = usage
        self.durationMs = durationMs
        self.costUSD = costUSD
        self.imported = imported
        self.cause = cause
    }

    private enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case status
        case failure
        case usage
        case durationMs = "duration_ms"
        case costUSD = "cost_usd"
        case imported
        case cause
    }
}

/// The tokens one turn used, added up over every model request in it.
public struct AgentRuntimeTurnUsage: Sendable, Equatable, Codable {
    /// All input tokens: uncached, plus cache reads, plus cache writes.
    ///
    /// Not a provider's `input_tokens`, which for Claude counts only the
    /// uncached part. The different name keeps a producer from passing that
    /// through as the total.
    public var totalInputTokens: Int
    /// The part of `total_input_tokens` read from the prompt cache.
    public var cacheReadInputTokens: Int?
    /// The part of `total_input_tokens` written to the prompt cache.
    public var cacheCreationInputTokens: Int?
    public var outputTokens: Int
    /// The part of `output_tokens` spent thinking, when the harness reports it.
    public var reasoningOutputTokens: Int?

    public init(
        totalInputTokens: Int, cacheReadInputTokens: Int? = nil,
        cacheCreationInputTokens: Int? = nil, outputTokens: Int,
        reasoningOutputTokens: Int? = nil
    ) {
        self.totalInputTokens = totalInputTokens
        self.cacheReadInputTokens = cacheReadInputTokens
        self.cacheCreationInputTokens = cacheCreationInputTokens
        self.outputTokens = outputTokens
        self.reasoningOutputTokens = reasoningOutputTokens
    }

    private enum CodingKeys: String, CodingKey {
        case totalInputTokens = "total_input_tokens"
        case cacheReadInputTokens = "cache_read_input_tokens"
        case cacheCreationInputTokens = "cache_creation_input_tokens"
        case outputTokens = "output_tokens"
        case reasoningOutputTokens = "reasoning_output_tokens"
    }
}

/// What kind of failure ended a turn, so the UI and the session status can
/// react without parsing messages.
public enum AgentFailureClass: AgentRuntimeOpenEnum {
    /// The plan's or the account's usage limit is reached; `reset_at` says
    /// until when.
    case usageLimit
    /// The model provider returned an error.
    case providerError
    /// The connection to the harness or the provider broke, a request
    /// stalled, or the runner crashed mid-turn.
    case transportError
    /// Sign-in or authorization failed.
    case permissionError
    /// The request was rejected as malformed.
    case validationError
    /// None of the above. On the wire this is the string `unknown`; a class
    /// this build does not know is `.unknown(_:)` instead.
    case unclassified
    case unknown(String)

    public static let knownCases: [AgentFailureClass] = [
        .usageLimit, .providerError, .transportError, .permissionError,
        .validationError, .unclassified,
    ]

    public var rawValue: String {
        switch self {
        case .usageLimit: "usage_limit"
        case .providerError: "provider_error"
        case .transportError: "transport_error"
        case .permissionError: "permission_error"
        case .validationError: "validation_error"
        case .unclassified: "unknown"
        case .unknown(let raw): raw
        }
    }
}

/// Why a turn failed. Producers strip credentials and tokens out of
/// `message` before they emit it.
public struct AgentRuntimeFailure: Sendable, Equatable, Codable {
    public var failureClass: AgentFailureClass
    /// One readable line, at most 4,096 characters.
    public var message: String
    /// The harness's or provider's own error code, at most 128 characters.
    public var code: String?
    /// Whether sending the same message again may work.
    public var retryable: Bool?
    /// For `usage_limit`: when the limit resets, ISO-8601 in UTC.
    public var resetAt: String?

    public init(
        failureClass: AgentFailureClass, message: String, code: String? = nil,
        retryable: Bool? = nil, resetAt: String? = nil
    ) {
        self.failureClass = failureClass
        self.message = message
        self.code = code
        self.retryable = retryable
        self.resetAt = resetAt
    }

    private enum CodingKeys: String, CodingKey {
        case failureClass = "class"
        case message
        case code
        case retryable
        case resetAt = "reset_at"
    }
}
