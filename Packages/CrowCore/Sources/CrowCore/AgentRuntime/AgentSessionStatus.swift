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

/// One live task as the status row lists it (crow#1696): enough to say what
/// runs, not the task's whole state, which its `task.updated` events carry.
public struct AgentBackgroundTaskSummary: Sendable, Equatable, Codable {
    public var taskID: String
    public var kind: AgentTaskKind
    /// The task's own one line, never a full command line
    /// (``AgentRuntimeTask/description``).
    public var description: String
    /// ISO-8601 in UTC.
    public var startedAt: String
    /// The subagent task whose agent launched this one; left out when the
    /// main conversation did.
    public var parentTaskID: String?

    public init(
        taskID: String, kind: AgentTaskKind, description: String, startedAt: String, parentTaskID: String? = nil
    ) {
        self.taskID = taskID
        self.kind = kind
        self.description = description
        self.startedAt = startedAt
        self.parentTaskID = parentTaskID
    }

    public init(_ task: AgentRuntimeTask) {
        self.init(
            taskID: task.taskID, kind: task.kind, description: task.description, startedAt: task.startedAt,
            parentTaskID: task.parentTaskID)
    }

    private enum CodingKeys: String, CodingKey {
        case taskID = "task_id"
        case kind
        case description
        case startedAt = "started_at"
        case parentTaskID = "parent_task_id"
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
    /// ISO-8601 in UTC: when the session last went from idle to working. A
    /// turn that starts while background work keeps the session working
    /// (``isWorkingInBackground``) continues that stretch.
    public var activityStartedAt: String?
    /// A short line about what the agent is doing right now ("Running
    /// swift", "Editing Session.swift"), or, with no turn open, the
    /// background work that keeps it working ("1 background command: make").
    /// Never a full command line, which can hold secrets.
    public var doingNow: String?
    /// What the session is blocked on. When several requests are open:
    /// approvals ahead of questions, newer ahead of older.
    public var pendingRequest: AgentPendingRequestSummary?
    /// Subagents running, whether or not the turn that launched them is
    /// still open: live subagent tasks, and the active turn's subagent calls
    /// still running (each counted once).
    public var runningSubagents: Int
    /// The live tasks that aren't housekeeping (`ambient`), oldest first,
    /// whether or not a turn is open (crow#1696): background commands,
    /// Monitors, subagents (a foreground one too) and workflows. Left out
    /// when empty.
    public var backgroundTasks: [AgentBackgroundTaskSummary]
    /// The class of the latest turn's failure, cleared when a turn
    /// completes.
    public var lastErrorClass: AgentFailureClass?
    /// The latest failure's message.
    public var lastError: String?
    /// For a `usage_limit` failure: when the limit resets, ISO-8601 in UTC.
    public var lastErrorResetAt: String?
    /// ISO-8601 in UTC, when the latest turn ended.
    public var latestTurnCompletedAt: String?
    /// The harness's latest guess at the operator's next message
    /// (`suggestion.updated`, crow#1734), until the next `turn.started` or
    /// `session.started` clears it. The SDK view shows it grayed out in an
    /// empty composer, so a reload still has it.
    public var promptSuggestion: AgentRuntimeSuggestion?
    /// The harness behind the session, from its latest `session.started`
    /// (crow#1868). Left out until a runner has started the conversation,
    /// and on a row stored before crow#1868 until the next one does.
    public var harness: AgentRuntimeHarness?
    /// What that harness can do, from the same `session.started`, so a
    /// reader that joins late (a snapshot) gates its controls the way a live
    /// one does. Left out with `harness`.
    public var capabilities: AgentRuntimeCapabilities?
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
        backgroundTasks: [AgentBackgroundTaskSummary] = [],
        lastErrorClass: AgentFailureClass? = nil, lastError: String? = nil,
        lastErrorResetAt: String? = nil, latestTurnCompletedAt: String? = nil,
        promptSuggestion: AgentRuntimeSuggestion? = nil, harness: AgentRuntimeHarness? = nil,
        capabilities: AgentRuntimeCapabilities? = nil, lastVisitedAt: String? = nil
    ) {
        self.sessionID = sessionID
        self.runStatus = runStatus
        self.activeTurnID = activeTurnID
        self.activityStartedAt = activityStartedAt
        self.doingNow = doingNow
        self.pendingRequest = pendingRequest
        self.runningSubagents = runningSubagents
        self.backgroundTasks = backgroundTasks
        self.lastErrorClass = lastErrorClass
        self.lastError = lastError
        self.lastErrorResetAt = lastErrorResetAt
        self.latestTurnCompletedAt = latestTurnCompletedAt
        self.promptSuggestion = promptSuggestion
        self.harness = harness
        self.capabilities = capabilities
        self.lastVisitedAt = lastVisitedAt
    }

    /// A live task keeps the session working, whether or not a turn is open
    /// (``AgentTaskKind/keepsSessionWorking``).
    public var isWorkingInBackground: Bool {
        backgroundTasks.contains { $0.kind.keepsSessionWorking }
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case runStatus = "run_status"
        case activeTurnID = "active_turn_id"
        case activityStartedAt = "activity_started_at"
        case doingNow = "doing_now"
        case pendingRequest = "pending_request"
        case runningSubagents = "running_subagents"
        case backgroundTasks = "background_tasks"
        case lastErrorClass = "last_error_class"
        case lastError = "last_error"
        case lastErrorResetAt = "last_error_reset_at"
        case latestTurnCompletedAt = "latest_turn_completed_at"
        case promptSuggestion = "prompt_suggestion"
        case harness
        case capabilities
        case lastVisitedAt = "last_visited_at"
    }

    // `background_tasks` is left out when empty, so a row stored before
    // crow#1696 reads the same and writes back unchanged. `harness` and
    // `capabilities` are left out while unknown, so one stored before
    // crow#1868 does too.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decode(UUID.self, forKey: .sessionID)
        runStatus = try c.decodeIfPresent(AgentRunStatus.self, forKey: .runStatus)
        activeTurnID = try c.decodeIfPresent(String.self, forKey: .activeTurnID)
        activityStartedAt = try c.decodeIfPresent(String.self, forKey: .activityStartedAt)
        doingNow = try c.decodeIfPresent(String.self, forKey: .doingNow)
        pendingRequest = try c.decodeIfPresent(AgentPendingRequestSummary.self, forKey: .pendingRequest)
        runningSubagents = try c.decode(Int.self, forKey: .runningSubagents)
        backgroundTasks = try c.decodeIfPresent([AgentBackgroundTaskSummary].self, forKey: .backgroundTasks) ?? []
        lastErrorClass = try c.decodeIfPresent(AgentFailureClass.self, forKey: .lastErrorClass)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        lastErrorResetAt = try c.decodeIfPresent(String.self, forKey: .lastErrorResetAt)
        latestTurnCompletedAt = try c.decodeIfPresent(String.self, forKey: .latestTurnCompletedAt)
        promptSuggestion = try c.decodeIfPresent(AgentRuntimeSuggestion.self, forKey: .promptSuggestion)
        harness = try c.decodeIfPresent(AgentRuntimeHarness.self, forKey: .harness)
        capabilities = try c.decodeIfPresent(AgentRuntimeCapabilities.self, forKey: .capabilities)
        lastVisitedAt = try c.decodeIfPresent(String.self, forKey: .lastVisitedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encodeIfPresent(runStatus, forKey: .runStatus)
        try c.encodeIfPresent(activeTurnID, forKey: .activeTurnID)
        try c.encodeIfPresent(activityStartedAt, forKey: .activityStartedAt)
        try c.encodeIfPresent(doingNow, forKey: .doingNow)
        try c.encodeIfPresent(pendingRequest, forKey: .pendingRequest)
        try c.encode(runningSubagents, forKey: .runningSubagents)
        if !backgroundTasks.isEmpty { try c.encode(backgroundTasks, forKey: .backgroundTasks) }
        try c.encodeIfPresent(lastErrorClass, forKey: .lastErrorClass)
        try c.encodeIfPresent(lastError, forKey: .lastError)
        try c.encodeIfPresent(lastErrorResetAt, forKey: .lastErrorResetAt)
        try c.encodeIfPresent(latestTurnCompletedAt, forKey: .latestTurnCompletedAt)
        try c.encodeIfPresent(promptSuggestion, forKey: .promptSuggestion)
        try c.encodeIfPresent(harness, forKey: .harness)
        try c.encodeIfPresent(capabilities, forKey: .capabilities)
        try c.encodeIfPresent(lastVisitedAt, forKey: .lastVisitedAt)
    }
}
