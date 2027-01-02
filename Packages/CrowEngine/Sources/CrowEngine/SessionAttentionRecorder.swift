import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

// How often a session needs the operator (crow#1812).
//
// `AgentInputRouter` reports each SDK input here with its origin; the event
// store's committed batches report the "needs you" asks. The recorder keeps
// the session's `attention` record in AppState and `store.json`, and copies it
// into `attentionSnapshots` when the session completes, archives, has a PR
// merge or is deleted, so the Scorecard's weekly rollup outlives the session.

/// Keeps every SDK session's attention record. crowd has one, on
/// `SessionService`; the input routers that carry the operator's inputs get
/// it. Writes go to the shared, injected `JSONStore` (#728).
@MainActor
public final class SessionAttentionRecorder {
    public let appState: AppState
    /// Nil keeps the record in memory only (tests).
    public let store: JSONStore?
    private let now: @Sendable () -> Date

    public init(appState: AppState, store: JSONStore?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.appState = appState
        self.store = store
        self.now = now
    }

    // MARK: - Inputs

    /// Count one input that reached an SDK session's agent, from `origin`.
    /// The session's first message, before it has a conversation, is its
    /// kickoff: recorded as such, never a touch, whoever sent it.
    public func noteInput(sessionID: UUID, _ input: AttentionInput, origin: AgentInputOrigin) {
        noteInput(sessionID: sessionID, input, source: origin.attentionSource)
    }

    /// Count one input from `source`. Terminal sessions are not counted.
    public func noteInput(sessionID: UUID, _ input: AttentionInput, source: AttentionSource) {
        guard let session = sdkSession(sessionID) else { return }
        var record = session.attention ?? SessionAttention()
        let at = now()
        if case .message = input, Self.awaitsKickoff(record, session: session) {
            record.kickoffAt = at
        } else {
            switch source {
            case .operator, .mcp: record.addTouch(input, viaMCP: source == .mcp, at: at)
            case .session: record.sessionSends += 1
            case .automation: return
            }
        }
        write(record, sessionID: sessionID)
    }

    /// Whether the session's next message is its kickoff: Crow has counted
    /// nothing for it, and its agent has no conversation yet.
    public func awaitsKickoff(sessionID: UUID) -> Bool {
        guard let session = sdkSession(sessionID) else { return false }
        return Self.awaitsKickoff(session.attention ?? SessionAttention(), session: session)
    }

    nonisolated static func awaitsKickoff(_ record: SessionAttention, session: Session) -> Bool {
        record.kickoffAt == nil && !record.hasInputs && (session.harnessConversationID ?? "").isEmpty
    }

    /// The kickoff went another way: `start-agent`'s first message, which
    /// crowd sends to the runtime directly. The caller checks
    /// ``awaitsKickoff(sessionID:)`` before it sends, since the conversation
    /// id may arrive before this does.
    public func markKickoff(sessionID: UUID) {
        guard let session = sdkSession(sessionID) else { return }
        var record = session.attention ?? SessionAttention()
        guard record.kickoffAt == nil, !record.hasInputs else { return }
        record.kickoffAt = now()
        write(record, sessionID: sessionID)
    }

    // MARK: - Asks

    /// Apply a committed batch's `request.opened` and `request.resolved`
    /// events: an ask opens once (the runtime sends a pending ask again when
    /// it changes), and its wait is added when it resolves, answered or not.
    public func noteRequests(sessionID: UUID, events: [AgentRuntimeEvent]) {
        guard let session = sdkSession(sessionID) else { return }
        var record = session.attention ?? SessionAttention()
        var changed = false
        for event in events {
            switch event.body {
            case .requestOpened(let request):
                guard request.status == .pending else { continue }
                if record.openAsk(request.requestID, at: Self.timestamp(request.createdAt) ?? now()) { changed = true }
            case .requestResolved(let request):
                let at = request.resolvedAt.flatMap(Self.timestamp) ?? now()
                if record.resolveAsk(request.requestID, at: at) { changed = true }
            default:
                continue
            }
        }
        guard changed else { return }
        write(record, sessionID: sessionID)
    }

    /// Feed every committed batch that opens or resolves a request to
    /// `recorder`. Runs for crowd's life.
    public nonisolated static func follow(_ store: AgentEventStore, recorder: SessionAttentionRecorder) async {
        for await batch in await store.committedBatches() {
            let events = batch.events.map(\.event).filter {
                switch $0.body {
                case .requestOpened, .requestResolved: true
                default: false
                }
            }
            guard !events.isEmpty else { continue }
            await recorder.noteRequests(sessionID: batch.sessionID, events: events)
        }
    }

    /// An ISO-8601 time from the runtime, with or without fractional seconds.
    nonisolated static func timestamp(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        return ISO8601DateFormatter().date(from: raw)
    }

    // MARK: - Snapshots

    /// Copy the session's record into the durable snapshots, replacing an
    /// older copy. Nothing happens for a session with no record.
    public func snapshot(sessionID: UUID) {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              let snapshot = SessionAttentionSnapshot(session, at: now()) else { return }
        save([sessionID.uuidString: snapshot])
    }

    /// Snapshot every session a merged PR names whose last copy predates the
    /// merge Crow saw. Called whenever the PR attributions change; a session
    /// already copied since its merge is left alone.
    public func snapshotMerged(_ attributions: [PRSessionAttribution]) {
        // Attributions outlive their sessions, so most ids here name one that
        // is gone: look each up once, not by walking every session.
        let sessions = Dictionary(
            appState.sessions.filter { $0.attention != nil }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        guard !sessions.isEmpty else { return }
        var taken: [String: SessionAttentionSnapshot] = [:]
        for attribution in attributions where attribution.state == "MERGED" {
            guard let mergedAt = attribution.mergedAt else { continue }
            for id in attribution.sessionIDs {
                guard let session = sessions[id] else { continue }
                let key = id.uuidString
                if let held = taken[key] ?? appState.attentionSnapshots[key], held.capturedAt >= mergedAt { continue }
                taken[key] = SessionAttentionSnapshot(session, at: now())
            }
        }
        save(taken)
    }

    /// Keep `taken`, by session UUID string, in one store write.
    private func save(_ taken: [String: SessionAttentionSnapshot]) {
        guard !taken.isEmpty else { return }
        appState.attentionSnapshots.merge(taken) { _, new in new }
        store?.mutate { $0.attentionSnapshots = ($0.attentionSnapshots ?? [:]).merging(taken) { _, new in new } }
    }

    // MARK: - Store

    private func sdkSession(_ id: UUID) -> Session? {
        guard let session = appState.sessions.first(where: { $0.id == id }), session.agentRuntime == .sdk else {
            return nil
        }
        return session
    }

    private func write(_ record: SessionAttention, sessionID: UUID) {
        if let i = appState.sessions.firstIndex(where: { $0.id == sessionID }) {
            appState.sessions[i].attention = record
        }
        store?.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == sessionID }) { data.sessions[i].attention = record }
        }
    }

    // MARK: - get-session

    /// `get-session`'s `attention`: the session's record at `now`, with the
    /// open asks' waits so far. Null for a terminal session (Crow can't count
    /// its inputs); zeros for an SDK session nothing has been counted for.
    public nonisolated static func field(for session: Session, now: Date = Date()) -> JSONValue {
        guard session.agentRuntime == .sdk else { return .null }
        let record = session.attention ?? SessionAttention()
        let fmt = ISO8601DateFormatter()
        func time(_ date: Date?) -> JSONValue { date.map { .string(fmt.string(from: $0)) } ?? .null }
        func seconds(_ value: Double) -> JSONValue { .double((value * 10).rounded() / 10) }
        var byKind: [String: JSONValue] = [:]
        for kind in AttentionTouchKind.allCases { byKind[kind.rawValue] = .int(record.count(kind)) }
        return .object([
            "measured": .bool(record.isMeasured),
            "kickoff_at": time(record.kickoffAt),
            "touches": .int(record.touches),
            "by_kind": .object(byKind),
            "messages": .object([
                "start": .int(record.messagesStart),
                "steer": .int(record.messagesSteer),
                "queue": .int(record.messagesQueue),
            ]),
            "via_mcp": .int(record.viaMCP),
            "session": .int(record.sessionSends),
            "first_touch_at": time(record.firstTouchAt),
            "last_touch_at": time(record.lastTouchAt),
            "asks": .object([
                "opened": .int(record.asksOpened),
                "resolved": .int(record.asksResolved),
                "open": .int(record.openAsks.count),
                "wait_total_s": seconds(record.totalWaitSeconds(now: now)),
                "wait_longest_s": seconds(record.longestWaitSeconds(now: now)),
                "open_wait_s": seconds(record.openWaits(now: now).reduce(0, +)),
            ]),
        ])
    }
}
