import Foundation

// How often a session needs the operator (crow#1812).
//
// Crow knows who sent each input to an SDK session's agent when it arrives
// (`AgentInputOrigin`). This record keeps the part of it that measures the
// operator's attention: the inputs a person sent after the kickoff prompt
// (touches), the inputs other Crow sessions sent (a Manager driving a coder
// with `crow send`, which are not touches), and the "needs you" asks the
// agent opened, with how long each waited. It lives on the session in
// `store.json`, and a copy (`SessionAttentionSnapshot`) outlives the session,
// so the Scorecard can roll it up by the week each PR merged.
//
// Only SDK sessions are counted: a terminal session's operator types straight
// into tmux, which Crow can't see.

/// One operator input to an SDK session's agent, as the attention record
/// counts it.
public enum AttentionInput: Sendable, Equatable {
    /// A message, by how it went in: it opened a turn (`start`), went into
    /// the running turn (`steer`), or waited for the next one (`queue`).
    case message(AgentMessageDelivery)
    /// An answer to the agent's question.
    case answer
    /// A decision on an approval.
    case approval
    /// Stop: the running turn, its process, or a task.
    case stop
    /// A session-card quick action the operator clicked.
    case quickAction

    public var kind: AttentionTouchKind {
        switch self {
        case .message: .message
        case .answer: .answer
        case .approval: .approval
        case .stop: .stop
        case .quickAction: .quickAction
        }
    }
}

/// The kinds of touch the record counts, with their wire names.
public enum AttentionTouchKind: String, Codable, Sendable, CaseIterable {
    case message
    case answer
    case approval
    case stop
    case quickAction = "quick_action"
}

/// Who an input came from, as the attention record sees it.
public enum AttentionSource: String, Sendable, Equatable, CaseIterable {
    /// A person: the web composer, or `crow send` from a shell that isn't a
    /// Crow session's. A touch.
    case `operator`
    /// A person through an MCP client (`send_prompt`, `answer_question`,
    /// `approve_request`, `interrupt_session`). A touch, also tallied as
    /// `via_mcp`.
    case mcp
    /// Another Crow session: `crow send` run with `$CROW_SESSION_ID` set,
    /// such as a Manager driving a coder. Tallied, never a touch.
    case session
    /// Crow itself: auto-respond, held prompts, the merge notice, jobs,
    /// dispatches and Scratch. Not counted.
    case automation

    /// Whether an input from here is a touch.
    public var isTouch: Bool { self == .operator || self == .mcp }
}

/// The attention record of one session (crow#1812).
///
/// Every field decodes tolerantly, so a record written by a later build (or
/// a damaged one) never fails the store's decode.
public struct SessionAttention: Codable, Sendable, Equatable {
    /// How many resolved waits `waits` keeps, oldest dropped first. The total
    /// and the longest count every wait.
    public static let keptWaits = 200

    /// When the session's kickoff prompt went to its SDK agent. The kickoff
    /// is not a touch. Nil when Crow never saw it go: a session from before
    /// this record, one moved from the terminal, a Manager or a review. Only
    /// a session with a kickoff is **measured**: Crow saw every input it got.
    public var kickoffAt: Date?

    /// Messages, by delivery.
    public var messagesStart: Int
    public var messagesSteer: Int
    public var messagesQueue: Int
    public var answers: Int
    public var approvals: Int
    public var stops: Int
    public var quickActions: Int
    /// How many of the touches came through an MCP client.
    public var viaMCP: Int
    /// Inputs from other Crow sessions (`crow send` with `from_session`).
    /// Not touches.
    public var sessionSends: Int
    public var firstTouchAt: Date?
    public var lastTouchAt: Date?

    /// "Needs you" asks (approvals and questions) the agent opened.
    public var asksOpened: Int
    public var asksResolved: Int
    /// Seconds the resolved asks waited, in all and the longest.
    public var waitTotalSeconds: Double
    public var waitLongestSeconds: Double
    /// Each resolved ask's wait, in seconds, the last ``keptWaits``.
    public var waits: [Double]
    /// The asks still open: request id → when the agent opened it.
    public var openAsks: [String: Date]

    public init(
        kickoffAt: Date? = nil,
        messagesStart: Int = 0, messagesSteer: Int = 0, messagesQueue: Int = 0,
        answers: Int = 0, approvals: Int = 0, stops: Int = 0, quickActions: Int = 0,
        viaMCP: Int = 0, sessionSends: Int = 0,
        firstTouchAt: Date? = nil, lastTouchAt: Date? = nil,
        asksOpened: Int = 0, asksResolved: Int = 0,
        waitTotalSeconds: Double = 0, waitLongestSeconds: Double = 0,
        waits: [Double] = [], openAsks: [String: Date] = [:]
    ) {
        self.kickoffAt = kickoffAt
        self.messagesStart = messagesStart
        self.messagesSteer = messagesSteer
        self.messagesQueue = messagesQueue
        self.answers = answers
        self.approvals = approvals
        self.stops = stops
        self.quickActions = quickActions
        self.viaMCP = viaMCP
        self.sessionSends = sessionSends
        self.firstTouchAt = firstTouchAt
        self.lastTouchAt = lastTouchAt
        self.asksOpened = asksOpened
        self.asksResolved = asksResolved
        self.waitTotalSeconds = waitTotalSeconds
        self.waitLongestSeconds = waitLongestSeconds
        self.waits = waits
        self.openAsks = openAsks
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func int(_ key: CodingKeys) -> Int { max(0, (try? c.decodeIfPresent(Int.self, forKey: key)) ?? nil ?? 0) }
        func double(_ key: CodingKeys) -> Double {
            max(0, (try? c.decodeIfPresent(Double.self, forKey: key)) ?? nil ?? 0)
        }
        func date(_ key: CodingKeys) -> Date? { (try? c.decodeIfPresent(Date.self, forKey: key)) ?? nil }
        kickoffAt = date(.kickoffAt)
        messagesStart = int(.messagesStart)
        messagesSteer = int(.messagesSteer)
        messagesQueue = int(.messagesQueue)
        answers = int(.answers)
        approvals = int(.approvals)
        stops = int(.stops)
        quickActions = int(.quickActions)
        viaMCP = int(.viaMCP)
        sessionSends = int(.sessionSends)
        firstTouchAt = date(.firstTouchAt)
        lastTouchAt = date(.lastTouchAt)
        asksOpened = int(.asksOpened)
        asksResolved = int(.asksResolved)
        waitTotalSeconds = double(.waitTotalSeconds)
        waitLongestSeconds = double(.waitLongestSeconds)
        waits = (try? c.decodeIfPresent([Double].self, forKey: .waits)) ?? nil ?? []
        openAsks = (try? c.decodeIfPresent([String: Date].self, forKey: .openAsks)) ?? nil ?? [:]
    }

    private enum CodingKeys: String, CodingKey {
        case kickoffAt, messagesStart, messagesSteer, messagesQueue, answers, approvals, stops, quickActions
        case viaMCP, sessionSends, firstTouchAt, lastTouchAt
        case asksOpened, asksResolved, waitTotalSeconds, waitLongestSeconds, waits, openAsks
    }

    // MARK: - Reading

    /// Whether Crow saw the kickoff, and so every input after it.
    public var isMeasured: Bool { kickoffAt != nil }

    public var messages: Int { messagesStart + messagesSteer + messagesQueue }

    /// Operator inputs after the kickoff, of every kind.
    public var touches: Int { messages + answers + approvals + stops + quickActions }

    /// The touches of one kind.
    public func count(_ kind: AttentionTouchKind) -> Int {
        switch kind {
        case .message: messages
        case .answer: answers
        case .approval: approvals
        case .stop: stops
        case .quickAction: quickActions
        }
    }

    /// Whether the session's agent got any input Crow counted (a touch or
    /// another session's send). A session with none has had no message
    /// since its kickoff, if Crow saw one.
    public var hasInputs: Bool { touches > 0 || sessionSends > 0 }

    /// Seconds the open asks have waited so far at `now`.
    public func openWaits(now: Date) -> [Double] {
        openAsks.values.map { max(0, now.timeIntervalSince($0)) }
    }

    /// Every ask's wait at `now`: the resolved ones, and the open ones so far.
    public func totalWaitSeconds(now: Date) -> Double {
        waitTotalSeconds + openWaits(now: now).reduce(0, +)
    }

    /// The longest wait at `now`, an open ask's included.
    public func longestWaitSeconds(now: Date) -> Double {
        max(waitLongestSeconds, openWaits(now: now).max() ?? 0)
    }

    // MARK: - Recording

    /// Count a touch at `date`.
    public mutating func addTouch(_ input: AttentionInput, viaMCP mcp: Bool, at date: Date) {
        switch input {
        case .message(let delivery):
            switch delivery {
            case .steer: messagesSteer += 1
            case .queue: messagesQueue += 1
            case .start, .unknown: messagesStart += 1
            }
        case .answer: answers += 1
        case .approval: approvals += 1
        case .stop: stops += 1
        case .quickAction: quickActions += 1
        }
        if mcp { viaMCP += 1 }
        if firstTouchAt == nil { firstTouchAt = date }
        lastTouchAt = date
    }

    /// The agent opened an ask at `openedAt`. False when it was already open
    /// (the runtime sends an ask again when it changes while still pending).
    @discardableResult
    public mutating func openAsk(_ requestID: String, at openedAt: Date) -> Bool {
        guard openAsks[requestID] == nil else { return false }
        openAsks[requestID] = openedAt
        asksOpened += 1
        return true
    }

    /// An open ask was resolved at `resolvedAt`, answered or not. False when
    /// it wasn't open here: opened before the record, or resolved already.
    @discardableResult
    public mutating func resolveAsk(_ requestID: String, at resolvedAt: Date) -> Bool {
        guard let openedAt = openAsks.removeValue(forKey: requestID) else { return false }
        let wait = max(0, resolvedAt.timeIntervalSince(openedAt))
        asksResolved += 1
        waitTotalSeconds += wait
        waitLongestSeconds = max(waitLongestSeconds, wait)
        waits.append(wait)
        if waits.count > Self.keptWaits { waits.removeFirst(waits.count - Self.keptWaits) }
        return true
    }
}

/// A session's attention record as it stood when the session completed,
/// archived, had a PR merge or was deleted (crow#1812). Kept in
/// `StoreData.attentionSnapshots`, keyed by session id, and never cascaded:
/// the Scorecard's weekly rollup and its baseline must survive the retention
/// reaper, with telemetry on or off.
public struct SessionAttentionSnapshot: Codable, Sendable, Equatable {
    public var sessionID: UUID
    public var kind: SessionKind
    public var agentRuntime: AgentRuntime
    /// When this copy was taken. A later copy of the same session replaces it.
    public var capturedAt: Date
    public var attention: SessionAttention

    public init(
        sessionID: UUID, kind: SessionKind, agentRuntime: AgentRuntime, capturedAt: Date,
        attention: SessionAttention
    ) {
        self.sessionID = sessionID
        self.kind = kind
        self.agentRuntime = agentRuntime
        self.capturedAt = capturedAt
        self.attention = attention
    }

    /// The snapshot of `session`'s record at `date`, or nil when it has none.
    public init?(_ session: Session, at date: Date) {
        guard let attention = session.attention else { return nil }
        self.init(
            sessionID: session.id, kind: session.kind, agentRuntime: session.agentRuntime, capturedAt: date,
            attention: attention)
    }
}
