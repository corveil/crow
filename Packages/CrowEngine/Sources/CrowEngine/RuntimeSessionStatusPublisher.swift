import CrowCore
import CrowPersistence
import Foundation

// Publishes each SDK-runtime session's derived status (#1621).
//
// An SDK session's status comes from its event store projections (#1619) and
// its runner (#1618), never from hooks. This keeps the derived
// `RuntimeSessionStatus` on the session's `SessionHookState`, and writes the
// `activity` and attention every existing reader (the sidebar, notifications,
// Follow, MCP's stuck list, PR automation) already reads, so those readers
// need no SDK branch. It runs on every committed batch, at cold load, when a
// runner changes state, and when a hold or a usage limit runs out.

extension RuntimeRunnerPhase {
    /// The phase a runner's state reads as. A runner asked to stop is going
    /// away, so it reads as gone. One starting because the operator began to
    /// type reads as the parked session it is for: typing changes no status.
    public init(_ info: AgentRunnerInfo) {
        switch info.state {
        case .stopped, .stopping: self = .gone
        case .starting: self = info.warmed ? .parked : .starting
        case .running, .reconnecting, .replacing: self = .live
        }
    }
}

extension RuntimeSessionStatusPublisher {
    /// The phase the session's status derives from: the runner's, except
    /// that no runner reads as parked when crowd parked it (crow#1818).
    public nonisolated static func phase(_ runner: RuntimeRunnerPhase, session: Session) -> RuntimeRunnerPhase {
        runner == .gone && session.isAgentParked ? .parked : runner
    }
}

/// At most one call per `interval`: the first runs at once, later ones in the
/// same window collapse into one at its end.
@MainActor
public final class CoalescedBroadcast {
    private let interval: TimeInterval
    private let now: () -> Date
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let send: @Sendable () async -> Void
    private var lastSent: Date?
    private var scheduled = false

    public init(
        interval: TimeInterval = 1,
        now: @escaping () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        send: @escaping @Sendable () async -> Void
    ) {
        self.interval = interval
        self.now = now
        self.sleep = sleep
        self.send = send
    }

    public func poke() {
        guard !scheduled else { return }
        let at = now()
        if let lastSent, at.timeIntervalSince(lastSent) < interval {
            scheduled = true
            let delay = interval - at.timeIntervalSince(lastSent)
            let sleep = self.sleep
            Task { @MainActor [weak self] in
                await sleep(delay)
                guard let self else { return }
                self.scheduled = false
                self.fire()
            }
        } else {
            fire()
        }
    }

    private func fire() {
        lastSent = now()
        let send = self.send
        Task { await send() }
    }
}

@MainActor
public final class RuntimeSessionStatusPublisher {
    private let appState: AppState
    private let store: JSONStore
    private let runnerPhase: @MainActor (UUID) -> RuntimeRunnerPhase
    private let now: () -> Date
    private let broadcast: CoalescedBroadcast
    /// Asks for `refresh(sessionID:)` at the given time; nil sleeps a task.
    private let wake: (@MainActor (UUID, Date) -> Void)?

    /// What the first publish waits for. Until both are in, a restart would
    /// publish a wrong state and then the right one, and the browser's
    /// snapshot diff would fire its notifications again: before the runners
    /// are reattached every runner reads as gone (`exited`), and before the
    /// cold load every session reads as having no run (`idle`). Until then
    /// the state persisted in `store.json` shows. They come in either order.
    public struct StartGates: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        /// ``start()``: the supervisor has reattached the runners a previous
        /// crowd left.
        public static let runners = StartGates(rawValue: 1 << 0)
        /// ``load(_:)`` or ``coldLoadFailed(_:)``: the store's rows are in.
        public static let coldLoad = StartGates(rawValue: 1 << 1)
    }

    private var waitingFor: StartGates
    private var ready: Bool { waitingFor.isEmpty }
    private let log: (String) -> Void
    private var rows: [UUID: AgentSessionStatus] = [:]
    private var pending: [UUID: [AgentRuntimeRequest]] = [:]
    private var highWater: [UUID: Int64] = [:]
    private var wakeTasks: [UUID: (at: Date, task: Task<Void, Never>)] = [:]

    /// - Parameters:
    ///   - runnerPhase: the session's runner, as the supervisor last saw it.
    ///   - broadcast: crowd's `changed` push; called at most once a second.
    ///   - wake: schedules a `refresh` at a time; nil uses a sleeping task.
    ///   - waitFor: what to wait for before publishing anything.
    ///   - log: where a failed cold load is reported.
    public init(
        appState: AppState,
        store: JSONStore,
        runnerPhase: @escaping @MainActor (UUID) -> RuntimeRunnerPhase,
        now: @escaping () -> Date = { Date() },
        broadcast: CoalescedBroadcast,
        wake: (@MainActor (UUID, Date) -> Void)? = nil,
        waitFor: StartGates = [],
        log: @escaping (String) -> Void = { _ in }
    ) {
        self.waitingFor = waitFor
        self.log = log
        self.appState = appState
        self.store = store
        self.runnerPhase = runnerPhase
        self.now = now
        self.broadcast = broadcast
        self.wake = wake
    }

    // MARK: - Inputs

    /// Seeds every session's row and pending requests from the store, then
    /// publishes every SDK session (once the runners are in too).
    public func load(_ cold: AgentEventStoreColdState) {
        for row in cold.rows {
            let id = row.status.sessionID
            hold(id, status: row.status, highWater: row.highWater, pendingRequests: cold.pendingRequests[id] ?? [])
        }
        lift(.coldLoad)
    }

    /// The cold load failed. Publishing goes ahead, so the runners' states
    /// still show, but a session with a live runner reads as having no run
    /// until its next event, so the log says why.
    public func coldLoadFailed(_ error: Error) {
        log("SDK session status: the event store's cold load failed (\(error.localizedDescription)); "
            + "an SDK session reads as having no run until its next event")
        lift(.coldLoad)
    }

    /// Whether `batch` needs the session's pending requests read again before
    /// it is applied: it opened or resolved one, or its status names a
    /// different first request than the one held (a batch missed in a gap).
    public func needsPendingRequests(_ batch: AgentCommittedBatch) -> Bool {
        let touches = batch.events.contains {
            switch $0.event.body {
            case .requestOpened, .requestResolved: true
            default: false
            }
        }
        if touches { return true }
        let held = RuntimeSessionStatus.orderedPending(pending[batch.sessionID] ?? []).first?.requestID
        return held != batch.status.pendingRequest?.requestID
    }

    /// Applies one committed batch. `pendingRequests` is the session's pending
    /// requests read after it, or nil to keep the ones held.
    public func apply(_ batch: AgentCommittedBatch, pendingRequests: [AgentRuntimeRequest]?) {
        guard hold(batch.sessionID, status: batch.status, highWater: batch.highWater,
                   pendingRequests: pendingRequests) else { return }
        refresh(sessionID: batch.sessionID)
    }

    /// Keeps the session's latest row and pending requests. False for a row
    /// no newer than the one held (a batch the cold load already covered).
    @discardableResult
    func hold(
        _ id: UUID, status: AgentSessionStatus, highWater mark: Int64, pendingRequests: [AgentRuntimeRequest]?
    ) -> Bool {
        if let held = highWater[id], mark <= held { return false }
        highWater[id] = mark
        rows[id] = status
        if let pendingRequests { pending[id] = pendingRequests }
        return true
    }

    // MARK: - Publishing

    /// Reading a session's pending requests after a batch failed. The held
    /// list stays, so a resolved request can read as pending until the next
    /// batch reads them again (``needsPendingRequests(_:)`` notices the
    /// mismatch); the log says why.
    public func pendingRequestsFailed(session id: UUID, _ error: Error) {
        log("SDK session status: reading \(id.uuidString)'s pending requests failed "
            + "(\(error.localizedDescription)); its last known requests stand until its next event")
    }

    /// The runners' states are known: the supervisor has reattached the
    /// runners a previous crowd left. Publishes once the cold load is in too.
    public func start() {
        lift(.runners)
    }

    private func lift(_ gate: StartGates) {
        waitingFor.remove(gate)
        if ready { refreshAll() }
    }

    /// Everything derived from here on is published.
    private func markPublishing() {
        if !appState.runtimeStatusPublishing { appState.runtimeStatusPublishing = true }
    }

    /// Every SDK session, and any session this published for before.
    public func refreshAll() {
        if ready { markPublishing() }
        var ids = Set(appState.sessions.filter { $0.agentRuntime == .sdk }.map(\.id))
        for session in appState.sessions where appState.existingHookState(for: session.id)?.runtimeStatus != nil {
            ids.insert(session.id)
        }
        for id in ids { refresh(sessionID: id) }
    }

    /// Derives the session's status and publishes it: the hook state, the
    /// persisted color subset when it changed, the usage limit, and a
    /// coalesced `changed` broadcast when anything changed.
    public func refresh(sessionID id: UUID) {
        guard ready else { return }
        markPublishing()
        guard let session = appState.sessions.first(where: { $0.id == id }) else {
            forget(id)
            return
        }
        guard session.agentRuntime == .sdk else {
            retire(id)
            return
        }
        let at = now()
        let hook = appState.hookState(for: id)
        let previous = hook.runtimeStatus
        let derived = RuntimeSessionStatus.derive(
            .init(runner: Self.phase(runnerPhase(id), session: session), status: rows[id],
                  pendingRequests: pending[id] ?? []),
            now: at)
        let published = RuntimeSessionStatus.publish(derived, previous: previous, now: at)

        let before = hook.persistedSnapshot
        hook.runtimeStatus = published
        hook.activityState = published.activity
        hook.pendingNotification = Self.notification(for: published, keeping: hook.pendingNotification, now: at)
        applyUsageLimit(published, to: hook, now: at)
        persistIfChanged(id, before: before, after: hook.persistedSnapshot)

        if published != previous { broadcast.poke() }
        // Webhooks (ADR 0054). Only out of a turn: a runner that comes back
        // reads `done` again for the run it finished before.
        if published.activity == .done, before.activityState == .working || before.activityState == .waiting {
            appState.onAgentDone?(id, nil)
        }
        scheduleWake(id, at: [published.holdingWorkingUntil, published.usageLimitResetsAt].compactMap { $0 }.min())
    }

    /// The session left the SDK runtime (it fell back to the terminal): its
    /// last word is the gone row's `idle` with nothing pending, and from now
    /// on its hooks drive it again.
    private func retire(_ id: UUID) {
        cancelWake(id)
        guard let hook = appState.existingHookState(for: id), hook.runtimeStatus != nil else { return }
        let before = hook.persistedSnapshot
        hook.runtimeStatus = nil
        hook.activityState = .idle
        hook.pendingNotification = nil
        if hook.usageLimit?.source == .runtime { hook.usageLimit = nil }
        persistIfChanged(id, before: before, after: hook.persistedSnapshot)
        broadcast.poke()
    }

    private func forget(_ id: UUID) {
        rows[id] = nil
        pending[id] = nil
        highWater[id] = nil
        cancelWake(id)
    }

    /// The attention as the `HookNotification` every reader of
    /// `pendingNotification` reads: `permission_prompt` or `question`, dated
    /// when the request opened, so `attention_since` keeps working. The same
    /// request keeps the same notification.
    static func notification(
        for status: RuntimeSessionStatus, keeping existing: HookNotification?, now: Date
    ) -> HookNotification? {
        guard let attention = status.attention else { return nil }
        let message = status.doingNow ?? "Waiting"
        let timestamp = status.attentionSince
            ?? (existing?.notificationType == attention.rawValue ? existing?.timestamp : nil)
            ?? now
        return HookNotification(message: message, notificationType: attention.rawValue, timestamp: timestamp)
    }

    /// A usage limit from the runtime sets `usage_limit` (and so holds
    /// automated prompts); anything else clears one the runtime set.
    private func applyUsageLimit(_ status: RuntimeSessionStatus, to hook: SessionHookState, now: Date) {
        guard status.agentState == .usageLimited else {
            if hook.usageLimit?.source == .runtime { hook.usageLimit = nil }
            return
        }
        let limit = AgentUsageLimit(
            detectedAt: status.latestRunCompletedAt.flatMap(RuntimeSessionStatus.parseTimestamp) ?? now,
            resetsAt: status.usageLimitResetsAt,
            message: status.lastError,
            source: .runtime,
            // The run's end time names the run, so a re-read of the same
            // failure keeps its first reading.
            turnID: status.latestRunCompletedAt)
        if let existing = hook.usageLimit, existing.isSameLimit(as: limit), existing.resetsAt == limit.resetsAt {
            return
        }
        hook.usageLimit = limit
    }

    /// `hookStates` in `store.json`, written only when the color subset
    /// changed, as the `hook-event` handler does. `doing_now` and the other
    /// runtime fields are never written there.
    private func persistIfChanged(_ id: UUID, before: PersistedHookState, after: PersistedHookState) {
        guard before != after else { return }
        let key = id.uuidString
        store.mutate { data in
            var map = data.hookStates ?? [:]
            map[key] = after
            data.hookStates = map
        }
    }

    // MARK: - Wakes

    private func scheduleWake(_ id: UUID, at date: Date?) {
        guard let date else {
            cancelWake(id)
            return
        }
        if let existing = wakeTasks[id], existing.at == date { return }
        cancelWake(id)
        if let wake {
            wake(id, date)
            wakeTasks[id] = (date, Task {})
            return
        }
        let delay = max(0, date.timeIntervalSince(now()))
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000) + 50_000_000)
            guard !Task.isCancelled, let self else { return }
            self.wakeTasks[id] = nil
            self.refresh(sessionID: id)
        }
        wakeTasks[id] = (date, task)
    }

    private func cancelWake(_ id: UUID) {
        wakeTasks[id]?.task.cancel()
        wakeTasks[id] = nil
    }

    // MARK: - Following the store

    /// Follows `store`: subscribes to its committed batches, cold-loads every
    /// status row and pending request, then applies each batch as it
    /// commits. Returns when the store closes.
    public nonisolated static func follow(_ store: AgentEventStore, publisher: RuntimeSessionStatusPublisher) async {
        // Subscribe first, so nothing committed during the cold load is
        // missed; `apply` skips what the cold load already covered.
        let batches = await store.committedBatches()
        do {
            let cold = try await store.coldLoad()
            await publisher.load(cold)
        } catch {
            await publisher.coldLoadFailed(error)
        }
        for await batch in batches {
            var pending: [AgentRuntimeRequest]?
            if await publisher.needsPendingRequests(batch) {
                do {
                    pending = try await store.pendingRequests(session: batch.sessionID)
                } catch {
                    await publisher.pendingRequestsFailed(session: batch.sessionID, error)
                }
            }
            await publisher.apply(batch, pendingRequests: pending)
        }
    }
}
