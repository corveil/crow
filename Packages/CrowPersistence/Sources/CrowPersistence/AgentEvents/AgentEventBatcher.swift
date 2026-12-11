import CrowCore
import Foundation

/// What one batcher flush did, for the caller to ack the runner from.
public struct AgentEventBatchReport: Sendable, Equatable {
    public var sessionID: UUID
    /// Every event id the batch covered, in the order they were added.
    public var eventIDs: [String]
    /// Ids the store stored now.
    public var storedEventIDs: [String]
    /// Ids the store had already stored.
    public var duplicateEventIDs: [String]
    /// Ids dropped before the commit: snapshots a later snapshot of the same
    /// item replaced (see `AgentEventBatcher.droppingSupersededSnapshots`).
    public var supersededEventIDs: [String]
    /// The store's result, or nil when the commit failed.
    public var result: AgentAppendResult?
    /// Why the commit failed, or nil.
    public var error: String?

    /// Every id the runner can stop resending: stored, already stored, or
    /// superseded by a later snapshot that was stored. Empty when the commit
    /// failed: nothing is acked, and the batcher commits those events again,
    /// ahead of anything newer.
    public var acknowledgedEventIDs: [String] {
        guard result != nil else { return [] }
        let acked = Set(storedEventIDs + duplicateEventIDs + supersededEventIDs)
        return eventIDs.filter(acked.contains)
    }
}

/// Collects one session's events and commits them to the store in batches
/// (CROW-1619).
///
/// A batch is flushed at `maxEvents` events, `maxBytes` of encoded events,
/// or `maxHold` after its first event arrived, whichever comes first. Before
/// a flush, an item snapshot that a later snapshot of the same item replaces
/// is dropped, but only when no other entity first appears between the two,
/// so the order items, turns and requests first appear in (and so their
/// ordinals) is kept. Batches commit one at a time, in order, and each
/// commit's outcome goes to `report`, which acks the runner from it.
///
/// A commit that fails keeps its events. They go first in the next commit,
/// which runs at the next flush or `retryDelay` later, whichever is sooner.
/// So no event of a runner is ever stored after an earlier one that wasn't:
/// the store's per-runner cursor and the runner's cumulative ack are both
/// high-water marks, and a later event stored first would make the failed
/// ones look already stored when the runner resends them.
public actor AgentEventBatcher {
    public struct Limits: Sendable, Equatable {
        public var maxEvents: Int
        public var maxBytes: Int
        public var maxHold: Duration
        /// How long after a failed commit its events are tried again when no
        /// flush comes sooner.
        public var retryDelay: Duration

        public init(
            maxEvents: Int = 64, maxBytes: Int = 1_048_576, maxHold: Duration = .milliseconds(100),
            retryDelay: Duration = .seconds(1)
        ) {
            self.maxEvents = maxEvents
            self.maxBytes = maxBytes
            self.maxHold = maxHold
            self.retryDelay = retryDelay
        }
    }

    public typealias Commit = @Sendable ([AgentEventInput]) async throws -> AgentAppendResult
    public typealias Report = @Sendable (AgentEventBatchReport) async -> Void
    public typealias Sleep = @Sendable (Duration) async throws -> Void

    public nonisolated let sessionID: UUID
    private let limits: Limits
    private let commit: Commit
    private let report: Report
    private let sleep: Sleep

    private var buffer: [AgentEventInput] = []
    private var bufferBytes = 0
    /// Bumped on every flush, so a hold timer for an earlier buffer is a no-op.
    private var generation = 0
    private var holdTask: Task<Void, Never>?
    /// The latest flush; the next waits for it, so batches commit in order.
    private var tail: Task<Void, Never>?
    /// The events of a commit that failed, committed ahead of anything newer.
    private var unstored: [AgentEventInput] = []
    private var retryTask: Task<Void, Never>?
    private let encoder = JSONEncoder()

    /// A batcher that commits through `commit`. `sleep` waits out the hold;
    /// tests pass one they control.
    public init(
        sessionID: UUID, limits: Limits = Limits(),
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        commit: @escaping Commit, report: @escaping Report
    ) {
        self.sessionID = sessionID
        self.limits = limits
        self.sleep = sleep
        self.commit = commit
        self.report = report
    }

    /// A batcher that appends to `store`.
    public init(
        store: AgentEventStore, sessionID: UUID, limits: Limits = Limits(),
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        report: @escaping Report
    ) {
        self.init(
            sessionID: sessionID, limits: limits, sleep: sleep,
            commit: { try await store.append(session: sessionID, events: $0) },
            report: report)
    }

    /// Adds one event. Returns once the event is buffered, or, when it fills
    /// the batch, once the batch is committed and reported.
    public func add(_ input: AgentEventInput) async {
        buffer.append(input)
        bufferBytes += (try? encoder.encode(input.event).count) ?? 0
        if buffer.count >= limits.maxEvents || bufferBytes >= limits.maxBytes {
            await flush()
        } else if buffer.count == 1 {
            let expected = generation
            let hold = limits.maxHold
            let sleep = self.sleep
            holdTask = Task { [weak self] in
                do { try await sleep(hold) } catch { return }
                await self?.holdExpired(generation: expected)
            }
        }
    }

    /// Commits whatever is buffered now, after the events of a commit that
    /// failed, and returns once it and every earlier batch are committed (or
    /// failed) and reported.
    public func flush() async {
        holdTask?.cancel()
        holdTask = nil
        generation += 1
        let batch = buffer
        buffer = []
        bufferBytes = 0
        let previous = tail
        let task = Task {
            await previous?.value
            await self.commitAndReport(batch)
        }
        tail = task
        await task.value
    }

    private func holdExpired(generation expected: Int) async {
        guard expected == generation, !buffer.isEmpty else { return }
        await flush()
    }

    private func commitAndReport(_ added: [AgentEventInput]) async {
        let batch = unstored + added
        unstored = []
        guard !batch.isEmpty else { return }
        retryTask?.cancel()
        retryTask = nil
        let (kept, dropped) = Self.droppingSupersededSnapshots(batch)
        var outcome = AgentEventBatchReport(
            sessionID: sessionID, eventIDs: batch.map(\.eventID), storedEventIDs: [],
            duplicateEventIDs: [], supersededEventIDs: dropped.map(\.eventID), result: nil, error: nil)
        do {
            let result = try await commit(kept)
            outcome.result = result
            outcome.storedEventIDs = result.stored.map(\.eventID)
            outcome.duplicateEventIDs = result.duplicateEventIDs
        } catch {
            outcome.error = String(describing: error)
            unstored = batch
            scheduleRetry()
        }
        await report(outcome)
    }

    private func scheduleRetry() {
        let delay = limits.retryDelay
        let sleep = self.sleep
        retryTask = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.retryUnstored()
        }
    }

    private func retryUnstored() async {
        guard !unstored.isEmpty else { return }
        await flush()
    }

    // MARK: - Superseded snapshots

    /// `batch` without the item snapshots a later snapshot replaces.
    ///
    /// An `item.upserted` is dropped when a later `item.upserted` of the same
    /// item follows it and no other entity (item, turn or request) first
    /// appears in the batch between the two. Dropping it then changes no
    /// final projection and no first-appearance order. Every other event is
    /// kept, in order.
    public static func droppingSupersededSnapshots(
        _ batch: [AgentEventInput]
    ) -> (kept: [AgentEventInput], dropped: [AgentEventInput]) {
        let keys = batch.map { entityKey(of: $0.event.body) }
        var firstIndex: [String: Int] = [:]
        for (index, key) in keys.enumerated() {
            if let key, firstIndex[key] == nil { firstIndex[key] = index }
        }
        // Indices where an entity first appears, in order.
        let firstAppearances = Set(firstIndex.values)

        var dropped: Set<Int> = []
        for (index, input) in batch.enumerated() {
            guard case .itemUpserted(let item) = input.event.body else { continue }
            let key = keys[index]
            guard let next = (index + 1..<batch.count).first(where: {
                if case .itemUpserted(let later) = batch[$0].event.body { return later.itemID == item.itemID }
                return false
            }) else { continue }
            let someoneElseFirstAppears = (index + 1..<next).contains {
                firstAppearances.contains($0) && keys[$0] != key
            }
            if !someoneElseFirstAppears { dropped.insert(index) }
        }
        var kept: [AgentEventInput] = []
        var removed: [AgentEventInput] = []
        for (index, input) in batch.enumerated() {
            if dropped.contains(index) { removed.append(input) } else { kept.append(input) }
        }
        return (kept, removed)
    }

    /// The entity an event is about, as `kind:id`, or nil.
    private static func entityKey(of body: AgentRuntimeEventBody) -> String? {
        switch body {
        case .itemUpserted(let item): "item:\(item.itemID)"
        case .itemDelta(let delta): "item:\(delta.itemID)"
        case .turnStarted(let turn): "turn:\(turn.turnID)"
        case .turnCompleted(let turn): "turn:\(turn.turnID)"
        case .requestOpened(let request), .requestResolved(let request): "request:\(request.requestID)"
        // A task has no ordinal, so where it first appears changes nothing.
        case .sessionStarted, .sessionEnded, .usageUpdated, .notice, .taskUpdated, .suggestionUpdated, .unknown: nil
        }
    }
}
