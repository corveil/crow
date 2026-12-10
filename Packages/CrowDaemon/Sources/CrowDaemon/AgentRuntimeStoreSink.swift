import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

/// The runner events' path into the session event store (crow#1620).
///
/// Each session gets an `AgentEventBatcher` over `AgentEventStore.append`.
/// After each commit, on that batcher's serial lane, the sink does two
/// things in this order:
///
/// 1. reports the commit to the supervisor, which acks the runner through
///    the last stored event;
/// 2. hands the stored events to `publish` (the `AgentEventHub`) in
///    `session_seq` order.
///
/// So an event is never acked or pushed before it is stored, and a client,
/// which drops anything at or below the sequence it has seen, never misses
/// one to a reordered publish. A commit that fails reports the error and
/// pushes nothing; the batcher keeps its events and commits them again,
/// ahead of anything newer.
actor StoreAgentRuntimeEventSink: AgentRuntimeEventSink {
    typealias Append = @Sendable (UUID, [AgentEventInput]) async throws -> AgentAppendResult
    typealias Publish = @Sendable (UUID, [AgentStoredEvent]) async -> Void

    private let store: AgentEventStore
    private let append: Append
    private let publish: Publish
    private let limits: AgentEventBatcher.Limits
    private let sleep: AgentEventBatcher.Sleep
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private nonisolated let handler = AgentRuntimeCommitHandlerBox()
    private var batchers: [UUID: AgentEventBatcher] = [:]
    /// The last commit's error per session, until a commit succeeds.
    private var failures: [UUID: String] = [:]

    /// `append` defaults to the store's own; tests pass one that fails.
    init(
        store: AgentEventStore,
        limits: AgentEventBatcher.Limits = AgentEventBatcher.Limits(),
        sleep: @escaping AgentEventBatcher.Sleep = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void = { _ in },
        append: Append? = nil,
        publish: @escaping Publish
    ) {
        self.store = store
        self.append = append ?? { session, inputs in try await store.append(session: session, events: inputs) }
        self.publish = publish
        self.limits = limits
        self.sleep = sleep
        self.now = now
        self.log = log
    }

    func submit(_ event: AgentRuntimeStoredEvent) async {
        await batcher(event.sessionID).add(input(event))
    }

    func flush(session: UUID) async throws {
        guard let batcher = batchers[session] else { return }
        await batcher.flush()
        if let why = failures[session] { throw AgentRuntimeEventSinkError.commitFailed(why) }
    }

    func lastStoredEventID(session: UUID, runnerID: String) async -> String? {
        try? await store.lastEventID(runnerID: runnerID)
    }

    func hasItems(session: UUID) async -> Bool {
        if let batcher = batchers[session] { await batcher.flush() }
        do {
            return try await store.hasItems(session: session)
        } catch {
            log("agent event store: can't tell whether session \(session.uuidString) has items: \(error)")
            return true
        }
    }

    /// Opens the store's file when it isn't open yet (crow#1677): crowd that
    /// started with the SDK runtime off opens it here, before the first
    /// runner starts.
    func prepare() async throws {
        guard await !store.isOpen else { return }
        do {
            try await store.open()
        } catch {
            throw AgentRuntimeEventSinkError.storeUnavailable(path: store.path, why: "\(error)")
        }
        log("agent event store: \(store.path)")
    }

    nonisolated func setCommitHandler(_ handler: @escaping @Sendable (AgentRuntimeCommit) async -> Void) {
        self.handler.set(handler)
    }

    // MARK: - Batches

    private func batcher(_ session: UUID) -> AgentEventBatcher {
        if let existing = batchers[session] { return existing }
        let append = self.append
        let batcher = AgentEventBatcher(
            sessionID: session, limits: limits, sleep: sleep,
            commit: { inputs in try await append(session, inputs) },
            report: { [weak self] report in await self?.committed(report) })
        batchers[session] = batcher
        return batcher
    }

    /// Runs on the batcher's lane: ack, then publish.
    private func committed(_ report: AgentEventBatchReport) async {
        let session = report.sessionID
        guard let result = report.result else {
            let why = report.error ?? "the commit failed"
            if failures[session] == nil {
                log("agent event store: session \(session.uuidString): \(report.eventIDs.count) event(s) "
                    + "weren't stored (\(why)); retrying")
            }
            failures[session] = why
            await handler.report(AgentRuntimeCommit(sessionID: session, ackThrough: [:], error: why))
            return
        }
        failures[session] = nil
        await handler.report(AgentRuntimeCommit(
            sessionID: session, ackThrough: AgentRuntimeCommit.ackThrough(report.acknowledgedEventIDs), error: nil))
        if !result.stored.isEmpty { await publish(session, result.stored) }
    }

    // MARK: - Decoding

    /// The store's input for a runner event. One that doesn't decode as the
    /// runtime event contract is stored as a `notice` under the same id, so
    /// it is still acked and the stream moves on.
    private func input(_ event: AgentRuntimeStoredEvent) -> AgentEventInput {
        let fromRunner = event.runnerID != AgentRuntimeStoredEvent.crowdRunnerID
        var decoded: AgentRuntimeEvent
        do {
            var object = event.event.objectValue ?? [:]
            // The envelope names the session; crowd's id for it wins.
            object["session_id"] = .string(event.sessionID.uuidString)
            decoded = try JSONDecoder().decode(AgentRuntimeEvent.self, from: JSONEncoder().encode(JSONValue.object(object)))
        } catch {
            let type = event.event.objectValue?["type"]?.stringValue ?? "?"
            log("agent event store: session \(event.sessionID.uuidString): event \(event.eventID) (\(type)) "
                + "doesn't decode (\(error)); storing a notice in its place")
            decoded = AgentRuntimeEvent(
                sessionID: event.sessionID, at: AgentRuntimeSupervisor.timestamp(now()),
                body: .notice(AgentRuntimeNotice(
                    level: .warning, code: "undecodable_event",
                    text: "Crow couldn't read a \(type) event from the SDK runtime.")))
        }
        decoded.sessionID = event.sessionID
        decoded.seq = nil
        decoded.sessionSeq = nil
        if fromRunner {
            decoded.runnerSeq = Int64(event.runnerSeq)
            return AgentEventInput(eventID: event.eventID, runnerID: event.runnerID, event: decoded)
        }
        decoded.runnerSeq = nil
        return AgentEventInput(eventID: event.eventID, event: decoded)
    }
}

enum AgentRuntimeEventSinkError: Error, LocalizedError, Equatable {
    case commitFailed(String)
    /// The event store's file wouldn't open, so no runner may start.
    case storeUnavailable(path: String, why: String)

    var errorDescription: String? {
        switch self {
        case .commitFailed(let why): "The agent event store didn't store the events: \(why)"
        case .storeUnavailable(let path, let why):
            "Crow couldn't open the SDK runtime's event store at \(path) (\(why)), so it starts no SDK agent: "
                + "nobody could see what it does."
        }
    }
}
