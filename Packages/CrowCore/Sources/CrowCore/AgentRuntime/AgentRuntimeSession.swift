import Foundation

/// The coding-agent harness behind a runtime session. Every harness emits the
/// same contract; its ``AgentRuntimeCapabilities`` say which parts it fills
/// in, so a reader branches on those, never on this name.
///
/// `codex` joined in crow#1868 (epic crow#1866): OpenAI's Codex, driven
/// through `codex app-server`. `opencode` joined in crow#2036 (epic
/// crow#2035, ADR 0050): OpenCode 2, driven through its own `opencode serve`.
/// `grok` joined in crow#2042: Grok Build, driven through `grok agent stdio`
/// over the Agent Client Protocol, and `antigravity` in crow#2044: Google's
/// Antigravity, through `agy acp`. Adding a harness is additive and doesn't
/// change `v` (ADR 0035).
public enum AgentRuntimeHarness: AgentRuntimeOpenEnum {
    case claude
    case codex
    case opencode
    case grok
    case antigravity
    case unknown(String)

    public static let knownCases: [AgentRuntimeHarness] = [.claude, .codex, .opencode, .grok, .antigravity]

    public var rawValue: String {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .opencode: "opencode"
        case .grok: "grok"
        case .antigravity: "antigravity"
        case .unknown(let raw): raw
        }
    }
}

/// `session.started`: a runner started, or resumed, the session's
/// conversation.
public struct AgentRuntimeSessionStarted: Sendable, Equatable, Codable {
    /// The harness's own conversation id (for Claude, the SDK session id;
    /// for Codex, the thread id; for OpenCode, Grok Build and Antigravity, their session id). Resuming by this id, in either runtime,
    /// continues the same conversation.
    public var conversationID: String
    public var harness: AgentRuntimeHarness
    /// The model the harness reports it is using.
    public var model: String?
    /// The harness's permission mode, as the harness names it (for Claude:
    /// `default`, `acceptEdits`, `plan`, `bypassPermissions`, …).
    public var permissionMode: String?
    /// The working directory the agent runs in: the session's worktree.
    public var cwd: String?
    /// The version of the installed harness CLI (for Claude, Claude Code's).
    public var harnessVersion: String?
    /// The version of the SDK the sidecar drives it with.
    public var sdkVersion: String?
    /// Where the harness says its credentials come from, as it reports it.
    /// Crow shows it and never reads the credentials.
    public var apiKeySource: String?
    /// What this harness can do on the runtime. Readers gate features on
    /// these. The status row keeps the latest, so a reader that joins later
    /// reads them from a snapshot (``AgentSessionStatus/capabilities``).
    public var capabilities: AgentRuntimeCapabilities

    public init(
        conversationID: String, harness: AgentRuntimeHarness, model: String? = nil,
        permissionMode: String? = nil, cwd: String? = nil, harnessVersion: String? = nil,
        sdkVersion: String? = nil, apiKeySource: String? = nil,
        capabilities: AgentRuntimeCapabilities
    ) {
        self.conversationID = conversationID
        self.harness = harness
        self.model = model
        self.permissionMode = permissionMode
        self.cwd = cwd
        self.harnessVersion = harnessVersion
        self.sdkVersion = sdkVersion
        self.apiKeySource = apiKeySource
        self.capabilities = capabilities
    }

    private enum CodingKeys: String, CodingKey {
        case conversationID = "conversation_id"
        case harness
        case model
        case permissionMode = "permission_mode"
        case cwd
        case harnessVersion = "harness_version"
        case sdkVersion = "sdk_version"
        case apiKeySource = "api_key_source"
        case capabilities
    }
}

/// Why a runner's session ended.
public enum AgentSessionEndReason: AgentRuntimeOpenEnum {
    /// The operator or crowd stopped it.
    case stopped
    /// The runner or the harness exited without being asked to.
    case crashed
    /// The conversation moved to the other runtime (SDK to terminal), which
    /// resumes it by id.
    case flipped
    case unknown(String)

    public static let knownCases: [AgentSessionEndReason] = [.stopped, .crashed, .flipped]

    public var rawValue: String {
        switch self {
        case .stopped: "stopped"
        case .crashed: "crashed"
        case .flipped: "flipped"
        case .unknown(let raw): raw
        }
    }
}

/// `session.ended`: the runner is gone. crowd closes a turn still open then:
/// `interrupted` when the operator stopped the runner, `failed` with
/// `transport_error` when it crashed.
public struct AgentRuntimeSessionEnded: Sendable, Equatable, Codable {
    public var reason: AgentSessionEndReason
    /// The runner's exit code, when it exited on its own.
    public var exitCode: Int?

    public init(reason: AgentSessionEndReason, exitCode: Int? = nil) {
        self.reason = reason
        self.exitCode = exitCode
    }

    private enum CodingKeys: String, CodingKey {
        case reason
        case exitCode = "exit_code"
    }
}

/// How much a notice matters.
public enum AgentNoticeLevel: AgentRuntimeOpenEnum {
    case info
    case warning
    case error
    case unknown(String)

    public static let knownCases: [AgentNoticeLevel] = [.info, .warning, .error]

    public var rawValue: String {
        switch self {
        case .info: "info"
        case .warning: "warning"
        case .error: "error"
        case .unknown(let raw): raw
        }
    }
}

/// `notice`: something to tell the operator that is not part of the
/// conversation, such as a compaction, a retried model request, or an
/// interrupt the harness did not answer.
public struct AgentRuntimeNotice: Sendable, Equatable, Codable {
    public var level: AgentNoticeLevel
    /// A stable snake_case code a reader can match on (for example
    /// `compacted`, `api_retry`, `interrupt_unresponsive`). New codes need no
    /// contract change; a reader shows `text` for a code it does not know.
    public var code: String
    /// One line for the operator.
    public var text: String
    /// The turn the notice belongs to, if any.
    public var turnID: String?
    /// Structured detail for readers that know the code.
    public var data: AgentRuntimeJSON?

    public init(
        level: AgentNoticeLevel, code: String, text: String, turnID: String? = nil,
        data: AgentRuntimeJSON? = nil
    ) {
        self.level = level
        self.code = code
        self.text = text
        self.turnID = turnID
        self.data = data
    }

    private enum CodingKeys: String, CodingKey {
        case level
        case code
        case text
        case turnID = "turn_id"
        case data
    }
}

/// `usage.updated`: how full the context window is, and plan rate limits when
/// the harness reports them. Either part may come alone.
public struct AgentRuntimeUsageUpdate: Sendable, Equatable, Codable {
    /// The turn the measurement was taken in, if any.
    public var turnID: String?
    public var context: AgentRuntimeContextUsage?
    /// The plan's rate-limit windows. Left out when this update says nothing
    /// about them.
    public var rateLimits: [AgentRuntimeRateLimit]?
    /// False when the producer asked for rate limits and the harness could
    /// not give them, so the UI shows "unavailable" rather than nothing.
    public var rateLimitsAvailable: Bool?

    public init(
        turnID: String? = nil, context: AgentRuntimeContextUsage? = nil,
        rateLimits: [AgentRuntimeRateLimit]? = nil, rateLimitsAvailable: Bool? = nil
    ) {
        self.turnID = turnID
        self.context = context
        self.rateLimits = rateLimits
        self.rateLimitsAvailable = rateLimitsAvailable
    }

    private enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case context
        case rateLimits = "rate_limits"
        case rateLimitsAvailable = "rate_limits_available"
    }
}

/// How much of the model's context window the conversation fills.
public struct AgentRuntimeContextUsage: Sendable, Equatable, Codable {
    /// Tokens the conversation takes now: input, cache reads and writes, and
    /// output of the latest request.
    public var usedTokens: Int
    /// The window's size, when known.
    public var windowTokens: Int?

    public init(usedTokens: Int, windowTokens: Int? = nil) {
        self.usedTokens = usedTokens
        self.windowTokens = windowTokens
    }

    private enum CodingKeys: String, CodingKey {
        case usedTokens = "used_tokens"
        case windowTokens = "window_tokens"
    }
}

/// Where a plan's rate-limit window stands.
public enum AgentRateLimitStatus: AgentRuntimeOpenEnum {
    case allowed
    /// Allowed, but close to the limit.
    case warning
    /// Over the limit until `resets_at`.
    case rejected
    case unknown(String)

    public static let knownCases: [AgentRateLimitStatus] = [.allowed, .warning, .rejected]

    public var rawValue: String {
        switch self {
        case .allowed: "allowed"
        case .warning: "warning"
        case .rejected: "rejected"
        case .unknown(let raw): raw
        }
    }
}

/// One rate-limit window of the operator's plan.
public struct AgentRuntimeRateLimit: Sendable, Equatable, Codable {
    /// The window, as the harness names it (for example `five_hour`,
    /// `seven_day`).
    public var window: String
    public var status: AgentRateLimitStatus
    /// How much of the window is used, 0–100, when reported.
    public var usedPercent: Double?
    /// When the window resets: ISO-8601 in UTC.
    public var resetsAt: String?
    /// When the harness reported this window, ISO-8601 in UTC, where it
    /// says (crow#1875). Codex sends its windows sparsely and its runner
    /// re-sends each one it has seen on every update, so an update's own
    /// time isn't each window's. Nil means the update's time.
    public var observedAt: String?

    public init(
        window: String, status: AgentRateLimitStatus, usedPercent: Double? = nil,
        resetsAt: String? = nil, observedAt: String? = nil
    ) {
        self.window = window
        self.status = status
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.observedAt = observedAt
    }

    /// ``resetsAt`` as a date; nil when absent or not ISO-8601.
    public var resetsAtDate: Date? { resetsAt.flatMap(Self.date) }

    /// ``observedAt`` as a date; nil when absent or not ISO-8601.
    public var observedAtDate: Date? { observedAt.flatMap(Self.date) }

    /// An ISO-8601 time as the runner writes it (`toISOString()`, with
    /// milliseconds), or without them.
    public static func date(_ text: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFraction.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    private enum CodingKeys: String, CodingKey {
        case window
        case status
        case usedPercent = "used_percent"
        case resetsAt = "resets_at"
        case observedAt = "observed_at"
    }
}
