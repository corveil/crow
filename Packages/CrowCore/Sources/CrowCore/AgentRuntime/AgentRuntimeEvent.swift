import Foundation

/// One event in an SDK-runtime session's stream: the envelope every event
/// shares, and its typed body.
///
/// On the wire the body is two keys, `type` and `payload`:
///
/// ```json
/// {"v":1,"session_id":"…","runner_seq":7,"at":"2026-12-08T19:20:01.250Z",
///  "type":"item.upserted","payload":{"item_id":"item:claude:toolu_01…", …}}
/// ```
public struct AgentRuntimeEvent: Sendable, Equatable, Codable {
    /// The contract version the producer wrote (`AgentRuntimeProtocol.version`).
    /// Decoding does not check it; see `isNewerThanThisBuild`.
    public var v: Int
    /// The Crow session the event belongs to.
    public var sessionID: UUID
    /// The runner's own counter. It starts at 1 when a runner starts and goes
    /// up by one per event that runner emits. crowd acks events by it and,
    /// after a reconnect, asks the runner for everything past the last one it
    /// stored. Left out of events crowd makes itself (for example the
    /// `session.ended` it writes when a runner dies).
    public var runnerSeq: Int64?
    /// The event store's global sequence, set when the event is stored. A
    /// producer leaves it out.
    public var seq: Int64?
    /// The event store's dense per-session sequence, set when the event is
    /// stored. A producer leaves it out.
    public var sessionSeq: Int64?
    /// When the producer made the event: ISO-8601 in UTC with milliseconds,
    /// for example `2026-12-08T19:20:01.250Z`.
    public var at: String
    /// What happened: the `type` and `payload` keys.
    public var body: AgentRuntimeEventBody

    public init(
        v: Int = AgentRuntimeProtocol.version,
        sessionID: UUID,
        runnerSeq: Int64? = nil,
        seq: Int64? = nil,
        sessionSeq: Int64? = nil,
        at: String,
        body: AgentRuntimeEventBody
    ) {
        self.v = v
        self.sessionID = sessionID
        self.runnerSeq = runnerSeq
        self.seq = seq
        self.sessionSeq = sessionSeq
        self.at = at
        self.body = body
    }

    /// The `type` on the wire.
    public var type: AgentRuntimeEventType { body.type }

    /// True when the producer wrote a contract version this build does not
    /// know. Such an event may decode and still mean something else, so a
    /// reader must not interpret it. crowd's event store rejects it on the
    /// way in (see `AgentRuntimeProtocol`).
    public var isNewerThanThisBuild: Bool { v > AgentRuntimeProtocol.version }

    private enum CodingKeys: String, CodingKey {
        case v
        case sessionID = "session_id"
        case runnerSeq = "runner_seq"
        case seq
        case sessionSeq = "session_seq"
        case at
        case type
        case payload
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        sessionID = try c.decode(UUID.self, forKey: .sessionID)
        runnerSeq = try c.decodeIfPresent(Int64.self, forKey: .runnerSeq)
        seq = try c.decodeIfPresent(Int64.self, forKey: .seq)
        sessionSeq = try c.decodeIfPresent(Int64.self, forKey: .sessionSeq)
        at = try c.decode(String.self, forKey: .at)
        let type = AgentRuntimeEventType(rawValue: try c.decode(String.self, forKey: .type))
        switch type {
        case .sessionStarted:
            body = .sessionStarted(try c.decode(AgentRuntimeSessionStarted.self, forKey: .payload))
        case .sessionEnded:
            body = .sessionEnded(try c.decode(AgentRuntimeSessionEnded.self, forKey: .payload))
        case .turnStarted:
            body = .turnStarted(try c.decode(AgentRuntimeTurnStarted.self, forKey: .payload))
        case .turnCompleted:
            body = .turnCompleted(try c.decode(AgentRuntimeTurnCompleted.self, forKey: .payload))
        case .itemUpserted:
            body = .itemUpserted(try c.decode(AgentRuntimeItem.self, forKey: .payload))
        case .itemDelta:
            body = .itemDelta(try c.decode(AgentRuntimeItemDelta.self, forKey: .payload))
        case .requestOpened:
            body = .requestOpened(try c.decode(AgentRuntimeRequest.self, forKey: .payload))
        case .requestResolved:
            body = .requestResolved(try c.decode(AgentRuntimeRequest.self, forKey: .payload))
        case .usageUpdated:
            body = .usageUpdated(try c.decode(AgentRuntimeUsageUpdate.self, forKey: .payload))
        case .notice:
            body = .notice(try c.decode(AgentRuntimeNotice.self, forKey: .payload))
        case .taskUpdated:
            body = .taskUpdated(try c.decode(AgentRuntimeTask.self, forKey: .payload))
        case .suggestionUpdated:
            body = .suggestionUpdated(try c.decode(AgentRuntimeSuggestion.self, forKey: .payload))
        case .unknown(let raw):
            body = .unknown(type: raw, raw: try c.decode(AgentRuntimeJSON.self, forKey: .payload))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(v, forKey: .v)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encodeIfPresent(runnerSeq, forKey: .runnerSeq)
        try c.encodeIfPresent(seq, forKey: .seq)
        try c.encodeIfPresent(sessionSeq, forKey: .sessionSeq)
        try c.encode(at, forKey: .at)
        try c.encode(body.type.rawValue, forKey: .type)
        switch body {
        case .sessionStarted(let p): try c.encode(p, forKey: .payload)
        case .sessionEnded(let p): try c.encode(p, forKey: .payload)
        case .turnStarted(let p): try c.encode(p, forKey: .payload)
        case .turnCompleted(let p): try c.encode(p, forKey: .payload)
        case .itemUpserted(let p): try c.encode(p, forKey: .payload)
        case .itemDelta(let p): try c.encode(p, forKey: .payload)
        case .requestOpened(let p): try c.encode(p, forKey: .payload)
        case .requestResolved(let p): try c.encode(p, forKey: .payload)
        case .usageUpdated(let p): try c.encode(p, forKey: .payload)
        case .notice(let p): try c.encode(p, forKey: .payload)
        case .taskUpdated(let p): try c.encode(p, forKey: .payload)
        case .suggestionUpdated(let p): try c.encode(p, forKey: .payload)
        case .unknown(_, let raw): try c.encode(raw, forKey: .payload)
        }
    }
}

/// What an event says: its `type` and the `payload` that type carries.
public enum AgentRuntimeEventBody: Sendable, Equatable {
    /// `session.started`: a runner started, or resumed, the session's
    /// conversation. Sent again when the conversation id changes (`/clear`).
    case sessionStarted(AgentRuntimeSessionStarted)
    /// `session.ended`: the runner stopped, crashed, or handed the
    /// conversation to the terminal runtime.
    case sessionEnded(AgentRuntimeSessionEnded)
    /// `turn.started`: the agent took a message and began a turn.
    case turnStarted(AgentRuntimeTurnStarted)
    /// `turn.completed`: a turn ended, however it ended.
    case turnCompleted(AgentRuntimeTurnCompleted)
    /// `item.upserted`: the full current state of one item. The latest
    /// snapshot for an `item_id` replaces every earlier one.
    case itemUpserted(AgentRuntimeItem)
    /// `item.delta`: text to append to an item's `text` while it streams,
    /// between snapshots.
    case itemDelta(AgentRuntimeItemDelta)
    /// `request.opened`: the agent is waiting on the operator. Sent again,
    /// with the same `request_id`, when the request changes while still
    /// pending (for example, after a restart it can only be answered by a
    /// message).
    case requestOpened(AgentRuntimeRequest)
    /// `request.resolved`: the request's final state, answered or not.
    case requestResolved(AgentRuntimeRequest)
    /// `usage.updated`: how full the context window is, and plan rate limits
    /// when the harness reports them.
    case usageUpdated(AgentRuntimeUsageUpdate)
    /// `notice`: something to tell the operator that is not part of the
    /// conversation.
    case notice(AgentRuntimeNotice)
    /// `task.updated`: the whole current state of one task (a background
    /// command, Monitor, subagent or workflow), each time it changes. The
    /// latest snapshot for a `task_id` replaces every earlier one.
    case taskUpdated(AgentRuntimeTask)
    /// `suggestion.updated`: the harness's guess at the operator's next
    /// message, after a turn (crow#1734). It holds until the next
    /// `turn.started` or `session.started`.
    case suggestionUpdated(AgentRuntimeSuggestion)
    /// An event type this build does not know, kept as it arrived so it can
    /// be stored and passed on unchanged.
    case unknown(type: String, raw: AgentRuntimeJSON)

    /// The `type` on the wire.
    public var type: AgentRuntimeEventType {
        switch self {
        case .sessionStarted: .sessionStarted
        case .sessionEnded: .sessionEnded
        case .turnStarted: .turnStarted
        case .turnCompleted: .turnCompleted
        case .itemUpserted: .itemUpserted
        case .itemDelta: .itemDelta
        case .requestOpened: .requestOpened
        case .requestResolved: .requestResolved
        case .usageUpdated: .usageUpdated
        case .notice: .notice
        case .taskUpdated: .taskUpdated
        case .suggestionUpdated: .suggestionUpdated
        case .unknown(let type, _): .unknown(type)
        }
    }
}

/// The event types of this contract version.
public enum AgentRuntimeEventType: AgentRuntimeOpenEnum {
    case sessionStarted
    case sessionEnded
    case turnStarted
    case turnCompleted
    case itemUpserted
    case itemDelta
    case requestOpened
    case requestResolved
    case usageUpdated
    case notice
    case taskUpdated
    case suggestionUpdated
    case unknown(String)

    public static let knownCases: [AgentRuntimeEventType] = [
        .sessionStarted, .sessionEnded, .turnStarted, .turnCompleted, .itemUpserted,
        .itemDelta, .requestOpened, .requestResolved, .usageUpdated, .notice, .taskUpdated,
        .suggestionUpdated,
    ]

    public var rawValue: String {
        switch self {
        case .sessionStarted: "session.started"
        case .sessionEnded: "session.ended"
        case .turnStarted: "turn.started"
        case .turnCompleted: "turn.completed"
        case .itemUpserted: "item.upserted"
        case .itemDelta: "item.delta"
        case .requestOpened: "request.opened"
        case .requestResolved: "request.resolved"
        case .usageUpdated: "usage.updated"
        case .notice: "notice"
        case .taskUpdated: "task.updated"
        case .suggestionUpdated: "suggestion.updated"
        case .unknown(let raw): raw
        }
    }
}
