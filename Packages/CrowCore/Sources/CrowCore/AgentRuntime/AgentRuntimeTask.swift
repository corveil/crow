import Foundation

// Background work as the runtime event contract carries it (crow#1695): a
// shell command, Monitor, subagent or workflow the harness runs as a task,
// which can outlive the turn that launched it.

/// What a task runs.
public enum AgentTaskKind: AgentRuntimeOpenEnum {
    /// A shell command (Claude's `Bash`, foreground or in the background).
    case shell
    /// A watch that reports events as they come (Claude's `Monitor`).
    case monitor
    /// A subagent (Claude's `Task` / `Agent`).
    case subagent
    /// A multi-agent workflow.
    case workflow
    /// Any other task the harness runs.
    case other
    case unknown(String)

    public static let knownCases: [AgentTaskKind] = [.shell, .monitor, .subagent, .workflow, .other]

    public var rawValue: String {
        switch self {
        case .shell: "shell"
        case .monitor: "monitor"
        case .subagent: "subagent"
        case .workflow: "workflow"
        case .other: "other"
        case .unknown(let raw): raw
        }
    }

    /// Whether a live task of this kind keeps its session working after the
    /// turn that launched it ends (crow#1696): the session doesn't read
    /// `done`, flags no completion, and `doing_now` names the task. This is
    /// the one place that rule lives. An ambient task never does, whatever
    /// its kind (``AgentRuntimeTask/keepsSessionWorking``).
    ///
    /// Crow's lifecycle (the runner's idle check, the reaper, the runtime
    /// switch) waits on every live task that isn't ambient, Monitors
    /// included: this rule is only about what the session reads as.
    public var keepsSessionWorking: Bool {
        switch self {
        case .subagent, .workflow, .other, .unknown:
            true
        // crow#1696 left this to the operator, and it went the suggested
        // way: Crow's background commands are mostly builds and test runs
        // Claude wakes on, and a long-lived dev server reading as "1
        // background command" is honest. `false` lets the session read done
        // while one runs, as a Monitor does.
        case .shell:
            true
        // A watch reports as events come, for as long as it is asked to: it
        // is not work the session waits to finish.
        case .monitor:
            false
        }
    }
}

/// Where a task stands. Only `running` is live; every other status is final.
public enum AgentTaskStatus: AgentRuntimeOpenEnum {
    case running
    case completed
    case failed
    /// Stopped before it finished, by the agent or the operator.
    case stopped
    /// It ended with the harness process that ran it (the query ended, or
    /// its runner stopped or crashed).
    case interrupted
    case unknown(String)

    public static let knownCases: [AgentTaskStatus] = [.running, .completed, .failed, .stopped, .interrupted]

    public var rawValue: String {
        switch self {
        case .running: "running"
        case .completed: "completed"
        case .failed: "failed"
        case .stopped: "stopped"
        case .interrupted: "interrupted"
        case .unknown(let raw): raw
        }
    }

    /// True while the task still runs. A status this build does not know is
    /// read as ended, so an unknown value never holds work open.
    public var isLive: Bool { self == .running }
}

/// What a task used, as the harness counts it. Each field is left out when
/// the harness doesn't report it (a shell command reports only its time).
public struct AgentRuntimeTaskUsage: Sendable, Equatable, Codable {
    public var totalTokens: Int?
    public var toolUses: Int?
    public var durationMs: Int?

    public init(totalTokens: Int? = nil, toolUses: Int? = nil, durationMs: Int? = nil) {
        self.totalTokens = totalTokens
        self.toolUses = toolUses
        self.durationMs = durationMs
    }

    private enum CodingKeys: String, CodingKey {
        case totalTokens = "total_tokens"
        case toolUses = "tool_uses"
        case durationMs = "duration_ms"
    }
}

/// `task.updated`: the whole current state of one task, sent each time it
/// changes. The latest snapshot for a `task_id` replaces every earlier one,
/// so a reader never merges fields, and a replay lands on the same state.
///
/// A task is independent of turns: one launched in the background keeps
/// running after its turn ends, until its own end, or until the harness
/// process that runs it ends (`interrupted`). A reader that shows activity
/// leaves out `ambient` tasks.
///
/// `description` is never a full command line: a command with no
/// description of its own is named by its program alone, as `doing_now`
/// names it. The launching tool call (`item_id`) keeps the full command.
public struct AgentRuntimeTask: Sendable, Equatable, Codable {
    /// The harness's own id for the task. Stable for the task's life; a
    /// resumed task keeps it and gets a new `run_id`.
    public var taskID: String
    /// One run of the task, when the harness names runs.
    public var runID: String?
    public var kind: AgentTaskKind
    public var status: AgentTaskStatus
    /// What the task does, in one line: its description, or a subagent's
    /// latest progress. At most 1,000 characters.
    public var description: String
    /// The tool call that launched the task, when known.
    public var itemID: String?
    /// The subagent task whose agent launched this one. Left out when the
    /// main conversation did. It may name a task that has already ended.
    public var parentTaskID: String?
    /// ISO-8601 in UTC.
    public var startedAt: String
    /// ISO-8601 in UTC, once `status` is final.
    public var endedAt: String?
    /// How it ended, in the harness's words: a command's exit, a subagent's
    /// final report. Set once the task ends, when the harness says.
    public var summary: String?
    public var usage: AgentRuntimeTaskUsage?
    /// For a subagent: the tool it used last.
    public var lastToolName: String?
    /// Running in the background, with nothing waiting on it. False while the
    /// tool call that launched it blocks on it (a foreground subagent).
    public var isBackgrounded: Bool
    /// Housekeeping, not activity: a reader that shows what is running
    /// leaves it out. Left out when false.
    public var ambient: Bool?

    public init(
        taskID: String, runID: String? = nil, kind: AgentTaskKind, status: AgentTaskStatus,
        description: String, itemID: String? = nil, parentTaskID: String? = nil,
        startedAt: String, endedAt: String? = nil, summary: String? = nil,
        usage: AgentRuntimeTaskUsage? = nil, lastToolName: String? = nil,
        isBackgrounded: Bool, ambient: Bool? = nil
    ) {
        self.taskID = taskID
        self.runID = runID
        self.kind = kind
        self.status = status
        self.description = description
        self.itemID = itemID
        self.parentTaskID = parentTaskID
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.summary = summary
        self.usage = usage
        self.lastToolName = lastToolName
        self.isBackgrounded = isBackgrounded
        self.ambient = ambient
    }

    /// Running, and not housekeeping: what a reader shows as work in progress,
    /// and what Crow's lifecycle never ends without saying so (crow#1696).
    public var isActivity: Bool { status.isLive && ambient != true }

    /// Activity that keeps its session working after its turn ends
    /// (``AgentTaskKind/keepsSessionWorking``).
    public var keepsSessionWorking: Bool { isActivity && kind.keepsSessionWorking }

    private enum CodingKeys: String, CodingKey {
        case taskID = "task_id"
        case runID = "run_id"
        case kind
        case status
        case description
        case itemID = "item_id"
        case parentTaskID = "parent_task_id"
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case summary
        case usage
        case lastToolName = "last_tool_name"
        case isBackgrounded = "is_backgrounded"
        case ambient
    }
}

/// What made the agent start a turn of its own, with no message from the
/// operator.
public enum AgentTurnCauseKind: AgentRuntimeOpenEnum {
    /// A task-notification delivery woke the agent: a task's end, a
    /// Monitor's event, or a delivery the harness frames as one.
    case taskNotification
    /// The harness's result names something else (a scheduled prompt, a
    /// peer's message): what was inferred when the turn began was wrong.
    case other
    case unknown(String)

    public static let knownCases: [AgentTurnCauseKind] = [.taskNotification, .other]

    public var rawValue: String {
        switch self {
        case .taskNotification: "task_notification"
        case .other: "other"
        case .unknown(let raw): raw
        }
    }
}

/// Why a turn with no `user_item_id` began: on `turn.started` as inferred,
/// on `turn.completed` as the harness's result says, which replaces it.
public struct AgentRuntimeTurnCause: Sendable, Equatable, Codable {
    public var kind: AgentTurnCauseKind
    /// `task_notification`: the task whose notification woke the agent,
    /// when that is known.
    public var taskID: String?

    public init(kind: AgentTurnCauseKind, taskID: String? = nil) {
        self.kind = kind
        self.taskID = taskID
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case taskID = "task_id"
    }
}
