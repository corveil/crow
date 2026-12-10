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

/// What one commit of a sink did, for the supervisor to ack the runner from
/// (crow#1620).
struct AgentRuntimeCommit: Sendable, Equatable {
    var sessionID: UUID
    /// Per runner, the highest `runner_seq` the commit covered: stored now,
    /// stored before, or replaced by a later snapshot that was stored. Empty
    /// when the commit failed.
    var ackThrough: [String: Int]
    /// Why the commit failed, nil when it succeeded.
    var error: String?
}

/// Where the supervisor puts each runner event.
///
/// The sink commits events in batches (crow#1620). `submit` hands one over
/// and returns once the sink holds it, in order; the commit comes later. After
/// each commit the sink calls the handler set with `setCommitHandler`, and
/// only then does crowd ack the runner. So an event is never acked before it
/// is stored: a crowd that dies first gets it again on reconnect, after the
/// last one the sink reports it stored.
///
/// A commit that fails keeps its events: the sink commits them again, ahead
/// of anything newer, at the next `flush` or on its own retry. Nothing is
/// acked until then, and a dead runner's journal is kept until it is stored.
protocol AgentRuntimeEventSink: Sendable {
    /// Hands one event over. Events of one runner come in `runner_seq` order.
    func submit(_ event: AgentRuntimeStoredEvent) async
    /// Commits everything the sink holds for `session` and returns once it is
    /// stored. Throws when that commit failed.
    func flush(session: UUID) async throws
    /// The id of the last event stored from this runner, nil when none.
    func lastStoredEventID(session: UUID, runnerID: String) async -> String?
    /// Where each commit is reported, in commit order per session. The last
    /// handler set wins.
    func setCommitHandler(_ handler: @escaping @Sendable (AgentRuntimeCommit) async -> Void)
    /// Gets the sink ready to store a new runner's events, or throws why it
    /// can't. The supervisor calls it before it starts a runner, and refuses
    /// the start when it throws (crow#1677): an agent whose events go nowhere
    /// is one nobody can see.
    func prepare() async throws
    /// Whether the store holds an item of `session` once what the sink holds
    /// for it is committed: its timeline has something to draw. A runner's
    /// first start reads a switched session's earlier turns back only when it
    /// has none (crow#1686). True when the sink can't tell, so turns that may
    /// be there already are never read back twice.
    func hasItems(session: UUID) async -> Bool
}

extension AgentRuntimeEventSink {
    /// Always ready.
    func prepare() async throws {}

    /// Can't tell: never read earlier turns back.
    func hasItems(session: UUID) async -> Bool { true }

    /// Stores one event now, with everything submitted before it. Throws when
    /// the commit failed.
    func store(_ event: AgentRuntimeStoredEvent) async throws {
        await submit(event)
        try await flush(session: event.sessionID)
    }

    /// The `runner_seq` of the last event stored from this runner; 0 when none.
    func lastStoredSeq(session: UUID, runnerID: String) async -> Int {
        guard let id = await lastStoredEventID(session: session, runnerID: runnerID) else { return 0 }
        return AgentRuntimeCommit.runnerSeq(ofEventID: id) ?? 0
    }
}

extension AgentRuntimeCommit {
    /// The `runner_seq` in `<runner_id>:<runner_seq>`, nil for any other id.
    static func runnerSeq(ofEventID id: String) -> Int? {
        guard let colon = id.lastIndex(of: ":") else { return nil }
        return Int(id[id.index(after: colon)...])
    }

    /// The runner in `<runner_id>:<runner_seq>`, nil for any other id.
    static func runnerID(ofEventID id: String) -> String? {
        guard let colon = id.lastIndex(of: ":"), runnerSeq(ofEventID: id) != nil else { return nil }
        return String(id[..<colon])
    }

    /// Per runner, the highest `runner_seq` among `eventIDs`. crowd's own
    /// events (`crowd:<uuid>`) carry none.
    static func ackThrough(_ eventIDs: [String]) -> [String: Int] {
        var through: [String: Int] = [:]
        for id in eventIDs {
            guard let runner = runnerID(ofEventID: id), runner != AgentRuntimeStoredEvent.crowdRunnerID,
                  let seq = runnerSeq(ofEventID: id) else { continue }
            through[runner] = max(through[runner] ?? 0, seq)
        }
        return through
    }
}

/// The last handler a sink was given, readable without waiting on the sink.
final class AgentRuntimeCommitHandlerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (AgentRuntimeCommit) async -> Void)?

    func set(_ handler: @escaping @Sendable (AgentRuntimeCommit) async -> Void) {
        lock.withLock { self.handler = handler }
    }

    func report(_ commit: AgentRuntimeCommit) async {
        let handler = lock.withLock { self.handler }
        await handler?(commit)
    }
}

/// Holds events in memory and commits each as it arrives. For tests: crowd
/// always stores events in the event store, which it opens before the first
/// runner starts (crow#1677).
actor InMemoryAgentRuntimeEventSink: AgentRuntimeEventSink {
    /// The newest events kept per session.
    let limit: Int
    private var events: [UUID: [AgentRuntimeStoredEvent]] = [:]
    private var lastIDs: [String: String] = [:]
    private nonisolated let handler = AgentRuntimeCommitHandlerBox()

    init(limit: Int = 2_000) {
        self.limit = limit
    }

    func submit(_ event: AgentRuntimeStoredEvent) async {
        var list = events[event.sessionID, default: []]
        list.append(event)
        if list.count > limit { list.removeFirst(list.count - limit) }
        events[event.sessionID] = list
        lastIDs[Self.key(event.sessionID, event.runnerID)] = event.eventID
        await handler.report(AgentRuntimeCommit(
            sessionID: event.sessionID, ackThrough: AgentRuntimeCommit.ackThrough([event.eventID]), error: nil))
    }

    func flush(session: UUID) {}

    func lastStoredEventID(session: UUID, runnerID: String) -> String? {
        lastIDs[Self.key(session, runnerID)]
    }

    func hasItems(session: UUID) -> Bool {
        (events[session] ?? []).contains { $0.event.objectValue?["type"]?.stringValue == "item.upserted" }
    }

    nonisolated func setCommitHandler(_ handler: @escaping @Sendable (AgentRuntimeCommit) async -> Void) {
        self.handler.set(handler)
    }

    func events(session: UUID) -> [AgentRuntimeStoredEvent] {
        events[session] ?? []
    }

    private static func key(_ session: UUID, _ runner: String) -> String {
        "\(session.uuidString)/\(runner)"
    }
}
