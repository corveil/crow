import Foundation

/// The request a session is blocked on, as the status row names it.
public struct AgentPendingRequestSummary: Sendable, Equatable, Codable {
    public var requestID: String
    public var kind: AgentRequestKind
    public var toolName: String?
    /// ISO-8601 in UTC, when the request opened.
    public var createdAt: String?
    /// A request answerable only by message does not block the turn the way
    /// a live one does, so readers tell the two apart by this.
    public var responseCapability: AgentRequestResponseCapability?

    public init(
        requestID: String, kind: AgentRequestKind, toolName: String? = nil,
        createdAt: String? = nil, responseCapability: AgentRequestResponseCapability? = nil
    ) {
        self.requestID = requestID
        self.kind = kind
        self.toolName = toolName
        self.createdAt = createdAt
        self.responseCapability = responseCapability
    }

    private enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case kind
        case toolName = "tool_name"
        case createdAt = "created_at"
        case responseCapability = "response_capability"
    }
}

/// One SDK-runtime session's status at a glance: the projection crowd keeps
/// up to date from the session's events, and what the sidebar pill, the
/// "doing now" line and the session list read.
///
/// The event store folds every event into this row, so a reader needs one
/// row per session rather than the event stream.
public struct AgentSessionStatus: Sendable, Equatable, Codable {
    public var sessionID: UUID
    /// The active turn's status, else the latest turn's. Left out before the
    /// first turn.
    public var runStatus: AgentRunStatus?
    /// The turn that is running or waiting, if any.
    public var activeTurnID: String?
    /// ISO-8601 in UTC: when the session last went from idle to working.
    public var activityStartedAt: String?
    /// A short line about what the agent is doing right now ("Running
    /// swift", "Editing Session.swift"). Never a full command line, which
    /// can hold secrets.
    public var doingNow: String?
    /// What the session is blocked on. When several requests are open:
    /// approvals ahead of questions, newer ahead of older.
    public var pendingRequest: AgentPendingRequestSummary?
    /// Subagents whose launching tool call is still running.
    public var runningSubagents: Int
    /// The class of the latest turn's failure, cleared when a turn
    /// completes.
    public var lastErrorClass: AgentFailureClass?
    /// The latest failure's message.
    public var lastError: String?
    /// For a `usage_limit` failure: when the limit resets, ISO-8601 in UTC.
    public var lastErrorResetAt: String?
    /// ISO-8601 in UTC, when the latest turn ended.
    public var latestTurnCompletedAt: String?
    /// ISO-8601 in UTC, when the operator last opened the session. A turn
    /// that completed after it is an unseen completion.
    ///
    /// Not written: the reducer leaves visits alone, and the authoritative
    /// visit time is `Session.lastVisitedAt`, which `mark-session-visited`
    /// sets and `unseen_completion` reads (#1621). The slot stays because the
    /// status row's contract (`schema.json`) names it; don't wire a reader
    /// to it.
    public var lastVisitedAt: String?

    public init(
        sessionID: UUID, runStatus: AgentRunStatus? = nil, activeTurnID: String? = nil,
        activityStartedAt: String? = nil, doingNow: String? = nil,
        pendingRequest: AgentPendingRequestSummary? = nil, runningSubagents: Int = 0,
        lastErrorClass: AgentFailureClass? = nil, lastError: String? = nil,
        lastErrorResetAt: String? = nil, latestTurnCompletedAt: String? = nil,
        lastVisitedAt: String? = nil
    ) {
        self.sessionID = sessionID
        self.runStatus = runStatus
        self.activeTurnID = activeTurnID
        self.activityStartedAt = activityStartedAt
        self.doingNow = doingNow
        self.pendingRequest = pendingRequest
        self.runningSubagents = runningSubagents
        self.lastErrorClass = lastErrorClass
        self.lastError = lastError
        self.lastErrorResetAt = lastErrorResetAt
        self.latestTurnCompletedAt = latestTurnCompletedAt
        self.lastVisitedAt = lastVisitedAt
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case runStatus = "run_status"
        case activeTurnID = "active_turn_id"
        case activityStartedAt = "activity_started_at"
        case doingNow = "doing_now"
        case pendingRequest = "pending_request"
        case runningSubagents = "running_subagents"
        case lastErrorClass = "last_error_class"
        case lastError = "last_error"
        case lastErrorResetAt = "last_error_reset_at"
        case latestTurnCompletedAt = "latest_turn_completed_at"
        case lastVisitedAt = "last_visited_at"
    }
}
