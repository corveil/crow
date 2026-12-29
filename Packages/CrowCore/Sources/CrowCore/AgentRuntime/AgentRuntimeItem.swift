import Foundation

/// What an item is.
public enum AgentItemKind: AgentRuntimeOpenEnum {
    /// A message the operator sent.
    case userMessage
    /// Text the agent wrote.
    case assistantMessage
    /// The agent's thinking.
    case reasoning
    /// One tool call and its result. A subagent is the tool call that
    /// launched it (`tool_kind` `task`); its own items name it as their
    /// `parent_item_id`.
    case toolCall
    /// The agent's task list, the Tasks panel's source.
    case todoList
    /// Rows and buttons the agent showed the operator (crow#1638), from a
    /// `show_component` call that succeeded.
    case component
    case unknown(String)

    public static let knownCases: [AgentItemKind] = [
        .userMessage, .assistantMessage, .reasoning, .toolCall, .todoList, .component,
    ]

    public var rawValue: String {
        switch self {
        case .userMessage: "user_message"
        case .assistantMessage: "assistant_message"
        case .reasoning: "reasoning"
        case .toolCall: "tool_call"
        case .todoList: "todo_list"
        case .component: "component"
        case .unknown(let raw): raw
        }
    }
}

/// Where an item stands.
public enum AgentItemStatus: AgentRuntimeOpenEnum {
    /// Known, with nothing happening to it.
    case idle
    /// Not started yet: a queued or steered message the agent has not taken
    /// in, or a tool call waiting its turn.
    case pending
    /// Streaming text, or a tool or subagent at work.
    case running
    /// Blocked on the operator: its tool call needs an approval or an answer.
    case waiting
    case completed
    case failed
    /// Withdrawn before it ran, or a steer the turn ended before taking.
    case cancelled
    /// Cut off by an interrupt or by the runner ending.
    case interrupted
    case unknown(String)

    public static let knownCases: [AgentItemStatus] = [
        .idle, .pending, .running, .waiting, .completed, .failed, .cancelled, .interrupted,
    ]

    public var rawValue: String {
        switch self {
        case .idle: "idle"
        case .pending: "pending"
        case .running: "running"
        case .waiting: "waiting"
        case .completed: "completed"
        case .failed: "failed"
        case .cancelled: "cancelled"
        case .interrupted: "interrupted"
        case .unknown(let raw): raw
        }
    }
}

/// What a tool call does, so a reader can pick a row without knowing every
/// tool name. This is the field consumers key on: every harness sets it, and
/// `tool_name` is only the harness's own name for the tool, which differs
/// from one harness to the next (crow#1868).
public enum AgentToolKind: AgentRuntimeOpenEnum {
    /// Runs a shell command (Claude's `Bash`, Codex's command execution).
    case command
    case fileRead
    /// Writes or edits files (Claude's `Edit`, `Write`, `MultiEdit`,
    /// `NotebookEdit`; Codex's file change). A change to several files is
    /// one `file_change` item per file, each with its own `result`, named as
    /// `AgentRuntimeID.file` says: a request about the change names the first
    /// file's item and covers them all.
    case fileChange
    case search
    case web
    /// A tool of an MCP server.
    case mcp
    /// Launches a subagent.
    case task
    /// Asks the operator questions (Claude's `AskUserQuestion`).
    case question
    case other
    case unknown(String)

    public static let knownCases: [AgentToolKind] = [
        .command, .fileRead, .fileChange, .search, .web, .mcp, .task, .question, .other,
    ]

    public var rawValue: String {
        switch self {
        case .command: "command"
        case .fileRead: "file_read"
        case .fileChange: "file_change"
        case .search: "search"
        case .web: "web"
        case .mcp: "mcp"
        case .task: "task"
        case .question: "question"
        case .other: "other"
        case .unknown(let raw): raw
        }
    }
}

/// How the operator sent a message.
public enum AgentMessageDelivery: AgentRuntimeOpenEnum {
    /// Opened a turn while none was running.
    case start
    /// Sent into the running turn, for the agent to take in at its next step.
    case steer
    /// Held until the running turn ends, then opens the next one.
    case queue
    case unknown(String)

    public static let knownCases: [AgentMessageDelivery] = [.start, .steer, .queue]

    public var rawValue: String {
        switch self {
        case .start: "start"
        case .steer: "steer"
        case .queue: "queue"
        case .unknown(let raw): raw
        }
    }
}

/// Where one entry of a task list stands.
public enum AgentTodoStatus: AgentRuntimeOpenEnum {
    case pending
    case inProgress
    case completed
    case unknown(String)

    public static let knownCases: [AgentTodoStatus] = [.pending, .inProgress, .completed]

    public var rawValue: String {
        switch self {
        case .pending: "pending"
        case .inProgress: "in_progress"
        case .completed: "completed"
        case .unknown(let raw): raw
        }
    }
}

/// One entry of the agent's task list.
public struct AgentRuntimeTodo: Sendable, Equatable, Codable {
    public var content: String
    public var status: AgentTodoStatus
    /// The entry phrased as what is happening now ("Running the tests"),
    /// shown while it is in progress.
    public var activeForm: String?

    public init(content: String, status: AgentTodoStatus, activeForm: String? = nil) {
        self.content = content
        self.status = status
        self.activeForm = activeForm
    }

    private enum CodingKeys: String, CodingKey {
        case content
        case status
        case activeForm = "active_form"
    }
}

/// An image the operator sent with a message, or one a tool call opened. The
/// event names the image; the bytes never travel in events.
public struct AgentRuntimeImageRef: Sendable, Equatable, Codable {
    /// For example `image/png`.
    public var mediaType: String
    public var byteLength: Int
    /// Lowercase hex SHA-256 of the image bytes.
    public var sha256: String
    /// The file's name in the session's artifact folder, for an image the
    /// operator uploaded there (crow#1631) or one the runner kept there
    /// because a tool call opened it. A reader shows it from
    /// `/artifacts/<session>/<name>`. Nil for an image sent as bytes.
    public var name: String?

    public init(mediaType: String, byteLength: Int, sha256: String, name: String? = nil) {
        self.mediaType = mediaType
        self.byteLength = byteLength
        self.sha256 = sha256
        self.name = name
    }

    private enum CodingKeys: String, CodingKey {
        case mediaType = "media_type"
        case byteLength = "byte_length"
        case sha256
        case name
    }
}

/// One entry in a turn: a message, a piece of thinking, a tool call or a
/// task list.
///
/// Items travel as whole snapshots in `item.upserted`. The latest snapshot
/// for an `item_id` replaces every earlier one, so a reader never merges
/// fields. Only `item.delta` appends, to `text`, between snapshots.
///
/// Which optional fields are set depends on `kind`:
/// - `user_message`: `text`, `delivery`, `images`;
/// - `assistant_message`, `reasoning`: `text`;
/// - `tool_call`: `tool_name`, `tool_kind`, `input`, then `output_text` and
///   `is_error` once it has a result, `progress` while it runs, when the
///   harness reports it, `result` when the tool reports one a
///   row draws from, `images` when it opened any, and the `*_truncated`
///   flags when a value was cut (see `AgentRuntimeLimits`);
/// - `todo_list`: `todos`;
/// - `component`: `component`.
public struct AgentRuntimeItem: Sendable, Equatable, Codable {
    /// Stable and derived from the harness's own ids; see `AgentRuntimeID`.
    public var itemID: String
    public var turnID: String
    /// For an item inside a subagent: the `task` tool call that launched
    /// it. Left out for items of the main conversation.
    public var parentItemID: String?
    public var kind: AgentItemKind
    public var status: AgentItemStatus
    /// ISO-8601 in UTC, when the item began.
    public var startedAt: String?
    /// ISO-8601 in UTC, when the item reached a final status.
    public var completedAt: String?

    /// The message or thinking text, in full as of this snapshot.
    public var text: String?
    /// `user_message`: how the operator sent it.
    public var delivery: AgentMessageDelivery?
    /// `user_message`: the images sent with it, in order. `tool_call`: the
    /// images it opened, each kept in the session's artifact folder.
    public var images: [AgentRuntimeImageRef]?

    /// `tool_call`: the tool's name as the harness gives it (`Bash`,
    /// `Edit`, `mcp__server__tool`, …). Each harness names its tools its own
    /// way, so a reader shows it but picks a row by `tool_kind`.
    public var toolName: String?
    /// `tool_call`: what the tool does. Every harness sets it, and it is
    /// what readers key on.
    public var toolKind: AgentToolKind?
    /// `tool_call`: the tool's full input, up to
    /// `AgentRuntimeLimits.maxToolInputBytes`. Over it, the input keeps its
    /// shape and only its long strings are cut (`AgentRuntimeLimits`).
    public var input: AgentRuntimeJSON?
    /// `tool_call`: the result as text, up to
    /// `AgentRuntimeLimits.maxToolOutputTextBytes`.
    public var outputText: String?
    /// `tool_call`: what a call still running says it is doing now, as its
    /// tool reports it ("Scanning 12 of 30 partitions"; Codex's
    /// `item/mcpToolCall/progress`, crow#1931). One line, at most
    /// `AgentRuntimeLimits.maxToolProgressCharacters`; each snapshot carries
    /// only the newest. It is not the result: that is `output_text`. Left out
    /// once the call has ended, however it ended.
    public var progress: String?
    /// `tool_call`: the tool reported an error.
    public var isError: Bool?
    /// `tool_call`: `input` was over its cap and some of its strings were
    /// cut, so a reader must not treat them as whole (a diff row shows the
    /// cut text, not a diff).
    public var inputTruncated: Bool?
    /// `tool_call`: `output_text` was over its cap and only its start is kept.
    public var outputTruncated: Bool?
    /// `tool_call`: the tool's structured result, in the contract's own shape
    /// for the tools whose rows draw from it, and left out for every other
    /// tool and for a result that has none (an error, say). One of:
    /// - `{"type": "command", "stdout", "stderr", "interrupted",
    ///   "exit_code"?}` (Bash): the command's two streams, kept apart. Image
    ///   data in stdout reads `[image]`. Left out when it only repeats
    ///   `output_text` (no stderr, not interrupted), so the output isn't
    ///   stored twice. `exit_code`: how it exited, when the harness reports
    ///   it (Codex);
    /// - `{"type": "command", "exit_code"}`: a command whose streams would
    ///   only repeat `output_text` (Codex merges them), with its exit code
    ///   (crow#1873);
    /// - `{"type": "file_change", "change": "create" | "update",
    ///   "file_path", "hunks": [{"old_start", "old_lines", "new_start",
    ///   "new_lines", "lines"}], "staged"?: true, "diff_unavailable"?: true}`
    ///   (Edit, MultiEdit, Write): the change as unified-diff hunks, each line
    ///   starting with `+`, `-` or a space. A created file can have no hunks;
    ///   its text is the input's `content`. `staged`: held for review instead
    ///   of written, so the file is unchanged and the hunks are the proposal.
    ///   `diff_unavailable`: the hunks don't describe the change (the diff
    ///   timed out, or the file was too large to diff); an update with
    ///   neither it nor hunks changed nothing. One result holds one file: a
    ///   harness that changes several files in one call (Codex) emits one
    ///   `file_change` item per file;
    /// - `{"type": "notebook_edit", "file_path", "new_source",
    ///   "old_source"?, "edit_mode"?}` (NotebookEdit): the cell before and
    ///   after;
    /// - `{"type": "web_search", "query", "links": [{"title", "url"}]}`
    ///   (WebSearch): the result links, as the search returned them (a reader
    ///   checks each URL before it links it).
    /// At most `AgentRuntimeLimits.maxToolResultBytes`, and no more than the
    /// rest of the item leaves of `maxToolItemBytes`; cut like `input`.
    public var result: AgentRuntimeJSON?
    /// `tool_call`: `result` was over its cap: some of its strings were cut,
    /// or, when `result` is left out, even its structure didn't fit.
    public var resultTruncated: Bool?

    /// `todo_list`: the whole list as of this snapshot.
    public var todos: [AgentRuntimeTodo]?

    /// `component`: what the agent showed, as the sidecar checked it.
    public var component: AgentRuntimeComponent?

    public init(
        itemID: String, turnID: String, parentItemID: String? = nil,
        kind: AgentItemKind, status: AgentItemStatus,
        startedAt: String? = nil, completedAt: String? = nil,
        text: String? = nil, delivery: AgentMessageDelivery? = nil,
        images: [AgentRuntimeImageRef]? = nil,
        toolName: String? = nil, toolKind: AgentToolKind? = nil,
        input: AgentRuntimeJSON? = nil, outputText: String? = nil, isError: Bool? = nil,
        inputTruncated: Bool? = nil, outputTruncated: Bool? = nil,
        result: AgentRuntimeJSON? = nil, resultTruncated: Bool? = nil,
        todos: [AgentRuntimeTodo]? = nil, component: AgentRuntimeComponent? = nil,
        progress: String? = nil
    ) {
        self.itemID = itemID
        self.turnID = turnID
        self.parentItemID = parentItemID
        self.kind = kind
        self.status = status
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.text = text
        self.delivery = delivery
        self.images = images
        self.toolName = toolName
        self.toolKind = toolKind
        self.input = input
        self.outputText = outputText
        self.isError = isError
        self.inputTruncated = inputTruncated
        self.outputTruncated = outputTruncated
        self.result = result
        self.resultTruncated = resultTruncated
        self.todos = todos
        self.component = component
        self.progress = progress
    }

    private enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case turnID = "turn_id"
        case parentItemID = "parent_item_id"
        case kind
        case status
        case startedAt = "started_at"
        case completedAt = "completed_at"
        case text
        case delivery
        case images
        case toolName = "tool_name"
        case toolKind = "tool_kind"
        case input
        case outputText = "output_text"
        case progress
        case isError = "is_error"
        case inputTruncated = "input_truncated"
        case outputTruncated = "output_truncated"
        case result
        case resultTruncated = "result_truncated"
        case todos
        case component
    }
}

/// Which text an `item.delta` streams.
public enum AgentItemDeltaStream: AgentRuntimeOpenEnum {
    /// Appends to an `assistant_message` item's `text`.
    case text
    /// Appends to a `reasoning` item's `text`.
    case thinking
    case unknown(String)

    public static let knownCases: [AgentItemDeltaStream] = [.text, .thinking]

    public var rawValue: String {
        switch self {
        case .text: "text"
        case .thinking: "thinking"
        case .unknown(let raw): raw
        }
    }
}

/// `item.delta`: text to append to a streaming item, between snapshots.
///
/// A delta can arrive before the item's first snapshot. It carries enough
/// to start the item then: a `text` delta starts an `assistant_message`, a
/// `thinking` delta a `reasoning` item, both `running`. The next
/// `item.upserted` for the id replaces whatever the deltas built.
public struct AgentRuntimeItemDelta: Sendable, Equatable, Codable {
    public var itemID: String
    public var turnID: String
    public var parentItemID: String?
    public var stream: AgentItemDeltaStream
    /// The text to append.
    public var text: String

    public init(
        itemID: String, turnID: String, parentItemID: String? = nil,
        stream: AgentItemDeltaStream, text: String
    ) {
        self.itemID = itemID
        self.turnID = turnID
        self.parentItemID = parentItemID
        self.stream = stream
        self.text = text
    }

    private enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case turnID = "turn_id"
        case parentItemID = "parent_item_id"
        case stream
        case text
    }
}
