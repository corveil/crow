import CrowIPC
import Foundation

/// One runtime event as crowd stores it (crow#1618).
struct AgentRuntimeStoredEvent: Sendable, Equatable {
    var sessionID: UUID
    /// `<runner_id>:<runner_seq>`, unique per session. crowd's own notices
    /// use `crowd:<uuid>`.
    var eventID: String
    /// The runner that sent it; `crowd` for crowd's own.
    var runnerID: String
    /// Its place in that runner's stream; 0 for crowd's own.
    var runnerSeq: Int
    /// The event as the runner sent it: the runtime event contract's envelope
    /// (ADR 0035), which decodes as `AgentRuntimeEvent`. crowd's own events
    /// are encoded from one.
    var event: JSONValue

    static let crowdRunnerID = "crowd"
}

/// Where the supervisor puts each runner event. crowd acks an event to its
/// runner only after `store` returns, so an event is never lost between
/// them: a crowd that dies first gets it again on reconnect, after the last
/// one the sink reports it stored.
///
/// `store` throws when the event wasn't stored. crowd then acks nothing
/// more on that connection and reconnects, and the runner resends from the
/// last stored event; a dead runner's journal is kept until it is stored.
protocol AgentRuntimeEventSink: Sendable {
    func store(_ event: AgentRuntimeStoredEvent) async throws
    /// The id of the last event stored from this runner, nil when none.
    func lastStoredEventID(session: UUID, runnerID: String) async -> String?
}

extension AgentRuntimeEventSink {
    /// The `runner_seq` of the last event stored from this runner; 0 when none.
    func lastStoredSeq(session: UUID, runnerID: String) async -> Int {
        guard let id = await lastStoredEventID(session: session, runnerID: runnerID),
              let colon = id.lastIndex(of: ":"), let seq = Int(id[id.index(after: colon)...]) else { return 0 }
        return seq
    }
}

/// Holds events in memory, for this ticket's wiring and for tests. #1619
/// replaces it with the session event store.
actor InMemoryAgentRuntimeEventSink: AgentRuntimeEventSink {
    /// The newest events kept per session.
    let limit: Int
    private var events: [UUID: [AgentRuntimeStoredEvent]] = [:]
    private var lastIDs: [String: String] = [:]

    init(limit: Int = 2_000) {
        self.limit = limit
    }

    func store(_ event: AgentRuntimeStoredEvent) {
        var list = events[event.sessionID, default: []]
        list.append(event)
        if list.count > limit { list.removeFirst(list.count - limit) }
        events[event.sessionID] = list
        lastIDs[Self.key(event.sessionID, event.runnerID)] = event.eventID
    }

    func lastStoredEventID(session: UUID, runnerID: String) -> String? {
        lastIDs[Self.key(session, runnerID)]
    }

    func events(session: UUID) -> [AgentRuntimeStoredEvent] {
        events[session] ?? []
    }

    private static func key(_ session: UUID, _ runner: String) -> String {
        "\(session.uuidString)/\(runner)"
    }
}
