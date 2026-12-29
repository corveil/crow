import Foundation

/// What a runtime request asks the operator for.
public enum AgentRequestKind: AgentRuntimeOpenEnum {
    /// Approve a shell command.
    case command
    /// Approve reading a file.
    case fileRead
    /// Approve writing or editing files.
    case fileChange
    /// Answer a form an MCP server asked for.
    case mcpElicitation
    /// Approve any other tool call.
    case permission
    /// Answer the agent's questions (Claude's `AskUserQuestion`).
    case userInput
    case unknown(String)

    public static let knownCases: [AgentRequestKind] = [
        .command, .fileRead, .fileChange, .mcpElicitation, .permission, .userInput,
    ]

    public var rawValue: String {
        switch self {
        case .command: "command"
        case .fileRead: "file_read"
        case .fileChange: "file_change"
        case .mcpElicitation: "mcp_elicitation"
        case .permission: "permission"
        case .userInput: "user_input"
        case .unknown(let raw): raw
        }
    }

    /// True for every kind except a question. Status readers show approvals
    /// ahead of questions.
    public var isApproval: Bool {
        switch self {
        case .userInput: false
        default: true
        }
    }
}

/// Where a runtime request stands.
public enum AgentRequestStatus: AgentRuntimeOpenEnum {
    case pending
    /// The operator answered it.
    case resolved
    /// It can no longer be answered: the runner that asked is gone.
    case expired
    /// The turn ended, or was interrupted, before an answer.
    case cancelled
    case unknown(String)

    public static let knownCases: [AgentRequestStatus] = [.pending, .resolved, .expired, .cancelled]

    public var rawValue: String {
        switch self {
        case .pending: "pending"
        case .resolved: "resolved"
        case .expired: "expired"
        case .cancelled: "cancelled"
        case .unknown(let raw): raw
        }
    }
}

/// The operator's answer to an approval.
public enum AgentRequestDecision: AgentRuntimeOpenEnum {
    /// Allow this one call.
    case accept
    /// Allow this call and calls like it for the rest of the session
    /// ("Always allow").
    case acceptForSession
    /// Allow this call and save a rule so calls like it are allowed from now
    /// on.
    case acceptAlways
    /// Refuse the call; the turn goes on, with `feedback` if given.
    case decline
    /// Refuse the call and stop the turn.
    case cancel
    case unknown(String)

    public static let knownCases: [AgentRequestDecision] = [
        .accept, .acceptForSession, .acceptAlways, .decline, .cancel,
    ]

    public var rawValue: String {
        switch self {
        case .accept: "accept"
        case .acceptForSession: "accept_for_session"
        case .acceptAlways: "accept_always"
        case .decline: "decline"
        case .cancel: "cancel"
        case .unknown(let raw): raw
        }
    }
}

/// The `type` of a request's `response_capability`.
public enum AgentResponseCapabilityType: AgentRuntimeOpenEnum {
    case live
    case message
    case notResumable
    case unknown(String)

    public static let knownCases: [AgentResponseCapabilityType] = [.live, .message, .notResumable]

    public var rawValue: String {
        switch self {
        case .live: "live"
        case .message: "message"
        case .notResumable: "not_resumable"
        case .unknown(let raw): raw
        }
    }
}

/// How the operator can answer a request now.
///
/// On the wire an object with a `type`:
/// `{"type":"live","supports_feedback":true}`, `{"type":"message"}`, or
/// `{"type":"not_resumable","reason":"…"}`.
public enum AgentRequestResponseCapability: Sendable, Equatable, Codable {
    /// The runner that asked is still waiting: an answer goes straight back
    /// into the turn. `supportsFeedback` says whether a decline can carry
    /// text for the agent.
    case live(supportsFeedback: Bool?)
    /// The runner that asked is gone (for example, crowd or the runner
    /// restarted), but the conversation resumes: the operator answers by
    /// sending an ordinary message.
    case message
    /// It cannot be answered at all; `reason` says why, for the operator.
    case notResumable(reason: String)
    /// A capability type this build does not know, kept as it arrived.
    case unknown(type: String, raw: AgentRuntimeJSON)

    public var type: AgentResponseCapabilityType {
        switch self {
        case .live: .live
        case .message: .message
        case .notResumable: .notResumable
        case .unknown(let type, _): .unknown(type)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case supportsFeedback = "supports_feedback"
        case reason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch AgentResponseCapabilityType(rawValue: try c.decode(String.self, forKey: .type)) {
        case .live:
            self = .live(supportsFeedback: try c.decodeIfPresent(Bool.self, forKey: .supportsFeedback))
        case .message:
            self = .message
        case .notResumable:
            self = .notResumable(reason: try c.decode(String.self, forKey: .reason))
        case .unknown(let type):
            self = .unknown(type: type, raw: try AgentRuntimeJSON(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        if case .unknown(_, let raw) = self {
            try raw.encode(to: encoder)
            return
        }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type.rawValue, forKey: .type)
        switch self {
        case .live(let supportsFeedback):
            try c.encodeIfPresent(supportsFeedback, forKey: .supportsFeedback)
        case .notResumable(let reason):
            try c.encode(reason, forKey: .reason)
        case .message, .unknown:
            break
        }
    }
}

/// One choice of a question.
public struct AgentRuntimeQuestionOption: Sendable, Equatable, Codable {
    public var label: String
    public var description: String?

    public init(label: String, description: String? = nil) {
        self.label = label
        self.description = description
    }
}

/// One question in a `user_input` request.
public struct AgentRuntimeQuestion: Sendable, Equatable, Codable {
    /// Unique within the request; `answers` is keyed by it.
    public var id: String
    /// A short label for the question (a chip, a tab).
    public var header: String?
    public var question: String
    /// Whether the operator may pick more than one option.
    public var multiSelect: Bool
    public var options: [AgentRuntimeQuestionOption]
    /// What a form's field takes when it is left unanswered, as an answer to
    /// it reads (a choice by its label), so a reader fills the field in with
    /// it (crow#1873). Nil for a question.
    public var defaultAnswer: [String]?
    /// True for a form's field that can't be sent empty (crow#1873). Nil
    /// for a question, and for a field the form doesn't need.
    public var required: Bool?

    public init(
        id: String, header: String? = nil, question: String, multiSelect: Bool,
        options: [AgentRuntimeQuestionOption], defaultAnswer: [String]? = nil, required: Bool? = nil
    ) {
        self.id = id
        self.header = header
        self.question = question
        self.multiSelect = multiSelect
        self.options = options
        self.defaultAnswer = defaultAnswer
        self.required = required
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case header
        case question
        case multiSelect = "multi_select"
        case options
        case defaultAnswer = "default"
        case required
    }
}

/// Something the agent is waiting on the operator for: an approval or an
/// answer.
///
/// `request.opened` and `request.resolved` both carry the whole request,
/// and the latest snapshot for a `request_id` wins, as items do.
public struct AgentRuntimeRequest: Sendable, Equatable, Codable {
    /// The tools whose approval is a plan's: Claude's, whose call carries the
    /// plan, and Grok Build's, whose request's `reason` is it (crow#2042).
    public static let planTools: Set<String> = ["ExitPlanMode", "exit_plan_mode"]

    /// See `AgentRuntimeID.request(toolUseID:harness:)`.
    public var requestID: String
    /// The tool-call item the request is about, when there is one.
    public var itemID: String?
    public var turnID: String
    public var kind: AgentRequestKind
    public var status: AgentRequestStatus
    public var responseCapability: AgentRequestResponseCapability
    /// ISO-8601 in UTC.
    public var createdAt: String
    /// ISO-8601 in UTC; set once `status` is no longer `pending`.
    public var resolvedAt: String?
    /// The tool the request is about, so a reader needs no item lookup.
    public var toolName: String?
    /// Why the harness asks, in its words, when it says.
    public var reason: String?
    /// `command`: the command the operator is asked to approve, when it can
    /// differ from its item's input (a Codex subcommand's approval, or a
    /// stdin approval naming the running process it writes to). Nil: the
    /// item's input is what is asked about (crow#1873).
    public var command: String?
    /// `command`: that command's working directory, when the harness names it.
    public var cwd: String?
    /// The path outside the allowed directories that triggered the request,
    /// when that is why it asks.
    public var blockedPath: String?
    /// The decisions the producer can carry out for this request. The UI
    /// offers only these; left out, it offers `accept` and `decline`.
    public var offeredDecisions: [AgentRequestDecision]?
    /// `user_input`: the questions, in order.
    public var questions: [AgentRuntimeQuestion]?
    /// The operator's decision, for an approval.
    public var decision: AgentRequestDecision?
    /// Text the operator sent with a decline.
    public var feedback: String?
    /// `user_input`: the chosen option labels (or the operator's own text)
    /// per question id.
    public var answers: [String: [String]]?

    public init(
        requestID: String, itemID: String? = nil, turnID: String,
        kind: AgentRequestKind, status: AgentRequestStatus,
        responseCapability: AgentRequestResponseCapability, createdAt: String,
        resolvedAt: String? = nil, toolName: String? = nil, reason: String? = nil,
        command: String? = nil, cwd: String? = nil,
        blockedPath: String? = nil, offeredDecisions: [AgentRequestDecision]? = nil,
        questions: [AgentRuntimeQuestion]? = nil, decision: AgentRequestDecision? = nil,
        feedback: String? = nil, answers: [String: [String]]? = nil
    ) {
        self.requestID = requestID
        self.itemID = itemID
        self.turnID = turnID
        self.kind = kind
        self.status = status
        self.responseCapability = responseCapability
        self.createdAt = createdAt
        self.resolvedAt = resolvedAt
        self.toolName = toolName
        self.reason = reason
        self.command = command
        self.cwd = cwd
        self.blockedPath = blockedPath
        self.offeredDecisions = offeredDecisions
        self.questions = questions
        self.decision = decision
        self.feedback = feedback
        self.answers = answers
    }

    private enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case itemID = "item_id"
        case turnID = "turn_id"
        case kind
        case status
        case responseCapability = "response_capability"
        case createdAt = "created_at"
        case resolvedAt = "resolved_at"
        case toolName = "tool_name"
        case reason
        case command
        case cwd
        case blockedPath = "blocked_path"
        case offeredDecisions = "offered_decisions"
        case questions
        case decision
        case feedback
        case answers
    }
}
