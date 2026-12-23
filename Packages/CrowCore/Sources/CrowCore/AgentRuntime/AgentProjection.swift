import Foundation

// The projections an SDK-runtime session's events fold into (CROW-1619,
// ADR 0035): its items, turns, runtime requests and status row.
//
// The event store keeps these rows in SQLite and calls `AgentProjection.apply`
// inside the transaction that stores the events, so the rows and the log
// never disagree. The reducer itself is pure: it reads and writes only the
// `AgentProjectionState` it is given, so it is tested without a database.

/// One item as the projections keep it: its latest snapshot, where it sits
/// in the session, and the events that created and last changed it.
public struct AgentItemProjection: Sendable, Equatable, Codable {
    /// The latest snapshot, with any `item.delta` text since applied.
    public var item: AgentRuntimeItem
    /// `main`, or the `item_id` of the `task` tool call whose subagent the
    /// item belongs to.
    public var threadID: String
    /// The order the session first saw the item in, from 1. A reader sorts
    /// by it; it never changes once given.
    public var ordinal: Int64
    public var createdSessionSeq: Int64
    public var updatedSessionSeq: Int64

    public init(
        item: AgentRuntimeItem, threadID: String, ordinal: Int64,
        createdSessionSeq: Int64, updatedSessionSeq: Int64
    ) {
        self.item = item
        self.threadID = threadID
        self.ordinal = ordinal
        self.createdSessionSeq = createdSessionSeq
        self.updatedSessionSeq = updatedSessionSeq
    }

    private enum CodingKeys: String, CodingKey {
        case item
        case threadID = "thread_id"
        case ordinal
        case createdSessionSeq = "created_session_seq"
        case updatedSessionSeq = "updated_session_seq"
    }
}

/// One turn as the projections keep it.
public struct AgentTurnProjection: Sendable, Equatable, Codable {
    public var turnID: String
    /// What `turn.started` and `turn.completed` said, except that a running
    /// turn reads `waiting` while one of its requests is pending.
    public var status: AgentRunStatus
    public var userItemID: String?
    /// Why the agent began the turn on its own: `turn.completed`'s `cause`
    /// when it has one, else `turn.started`'s.
    public var cause: AgentRuntimeTurnCause?
    /// ISO-8601 in UTC: the `at` of the turn's `turn.started`.
    public var startedAt: String?
    /// ISO-8601 in UTC: the `at` of the turn's `turn.completed`.
    public var endedAt: String?
    public var failure: AgentRuntimeFailure?
    public var usage: AgentRuntimeTurnUsage?
    public var durationMs: Int?
    public var costUSD: Double?
    /// The latest context-window reading taken in this turn.
    public var context: AgentRuntimeContextUsage?
    /// `true` for an earlier turn read back from the transcript (CROW-1686).
    public var imported: Bool?
    /// The order the session first saw the turn in, from 1.
    public var ordinal: Int64
    public var createdSessionSeq: Int64
    public var updatedSessionSeq: Int64

    public init(
        turnID: String, status: AgentRunStatus, userItemID: String? = nil,
        cause: AgentRuntimeTurnCause? = nil, startedAt: String? = nil, endedAt: String? = nil, failure: AgentRuntimeFailure? = nil,
        usage: AgentRuntimeTurnUsage? = nil, durationMs: Int? = nil, costUSD: Double? = nil,
        context: AgentRuntimeContextUsage? = nil, imported: Bool? = nil, ordinal: Int64,
        createdSessionSeq: Int64, updatedSessionSeq: Int64
    ) {
        self.turnID = turnID
        self.status = status
        self.userItemID = userItemID
        self.cause = cause
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.failure = failure
        self.usage = usage
        self.durationMs = durationMs
        self.costUSD = costUSD
        self.context = context
        self.imported = imported
        self.ordinal = ordinal
        self.createdSessionSeq = createdSessionSeq
        self.updatedSessionSeq = updatedSessionSeq
    }

    private enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case status
        case userItemID = "user_item_id"
        case cause
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case failure
        case usage
        case durationMs = "duration_ms"
        case costUSD = "cost_usd"
        case context
        case imported
        case ordinal
        case createdSessionSeq = "created_session_seq"
        case updatedSessionSeq = "updated_session_seq"
    }
}

/// One runtime request as the projections keep it: its latest snapshot.
public struct AgentRequestProjection: Sendable, Equatable, Codable {
    public var request: AgentRuntimeRequest
    public var createdSessionSeq: Int64
    public var updatedSessionSeq: Int64

    public init(request: AgentRuntimeRequest, createdSessionSeq: Int64, updatedSessionSeq: Int64) {
        self.request = request
        self.createdSessionSeq = createdSessionSeq
        self.updatedSessionSeq = updatedSessionSeq
    }

    private enum CodingKeys: String, CodingKey {
        case request
        case createdSessionSeq = "created_session_seq"
        case updatedSessionSeq = "updated_session_seq"
    }
}

/// One task as the projections keep it: its latest snapshot (crow#1695).
/// Tasks are independent of turns: a background one outlives its turn.
public struct AgentTaskProjection: Sendable, Equatable, Codable {
    public var task: AgentRuntimeTask
    public var createdSessionSeq: Int64
    public var updatedSessionSeq: Int64

    public init(task: AgentRuntimeTask, createdSessionSeq: Int64, updatedSessionSeq: Int64) {
        self.task = task
        self.createdSessionSeq = createdSessionSeq
        self.updatedSessionSeq = updatedSessionSeq
    }

    private enum CodingKeys: String, CodingKey {
        case task
        case createdSessionSeq = "created_session_seq"
        case updatedSessionSeq = "updated_session_seq"
    }
}

/// Which rows an `apply` changed, so a store writes back only those.
public struct AgentProjectionChanges: Sendable, Equatable {
    public var itemIDs: Set<String> = []
    public var turnIDs: Set<String> = []
    public var requestIDs: Set<String> = []
    public var taskIDs: Set<String> = []
    /// The status row, or the session's counters beside it, changed.
    public var status = false

    public init() {}

    public var isEmpty: Bool {
        itemIDs.isEmpty && turnIDs.isEmpty && requestIDs.isEmpty && taskIDs.isEmpty && !status
    }
}

/// What the reducer reads and writes for one session.
///
/// A store needn't hold a session's every row in memory. The reducer reads
/// only the status row and counters, the rows the events name, the active
/// and latest turns, every pending request, every live task of the session
/// and the tool call that launched it, and the open items of the active
/// turn. Before applying events a store loads the status row and counters,
/// then every pending request and every live task with its launching item,
/// then what
/// `AgentProjection.rowsToLoad(for:status:latestTurnID:)` names. Because the
/// reducer reads nothing else, its result doesn't depend on how the events
/// were batched. A row missing from the state is treated as new, so leaving
/// out a row the events name gives it a new ordinal.
public struct AgentProjectionState: Sendable, Equatable {
    public var sessionID: UUID
    public var status: AgentSessionStatus
    /// The newest turn the session has seen.
    public var latestTurnID: String?
    /// How many items, and turns, have been given an ordinal.
    public var itemCount: Int64
    public var turnCount: Int64
    /// The highest `session_seq` applied so far.
    public var highWater: Int64
    public var items: [String: AgentItemProjection]
    public var turns: [String: AgentTurnProjection]
    public var requests: [String: AgentRequestProjection]
    /// Tasks by `task_id`: every live one, and any the events named.
    public var tasks: [String: AgentTaskProjection]
    /// What `apply` changed since the caller last reset this.
    public var changes: AgentProjectionChanges

    public init(
        sessionID: UUID, status: AgentSessionStatus? = nil, latestTurnID: String? = nil,
        itemCount: Int64 = 0, turnCount: Int64 = 0, highWater: Int64 = 0,
        items: [String: AgentItemProjection] = [:], turns: [String: AgentTurnProjection] = [:],
        requests: [String: AgentRequestProjection] = [:], tasks: [String: AgentTaskProjection] = [:]
    ) {
        self.sessionID = sessionID
        self.status = status ?? AgentSessionStatus(sessionID: sessionID)
        self.latestTurnID = latestTurnID
        self.itemCount = itemCount
        self.turnCount = turnCount
        self.highWater = highWater
        self.items = items
        self.turns = turns
        self.requests = requests
        self.tasks = tasks
        self.changes = AgentProjectionChanges()
    }

    /// Items sorted by ordinal.
    public var orderedItems: [AgentItemProjection] {
        items.values.sorted { $0.ordinal < $1.ordinal }
    }

    /// Pending requests, the one the status row names first: approvals ahead
    /// of questions, newer ahead of older.
    public var pendingRequests: [AgentRuntimeRequest] {
        AgentProjection.orderedPending(requests.values.filter { $0.request.status == .pending })
            .map(\.request)
    }

    /// Tasks still running, oldest first; ambient ones included.
    public var liveTasks: [AgentRuntimeTask] {
        AgentProjection.ordered(tasks.values.filter { $0.task.status.isLive }).map(\.task)
    }
}

/// The ids of the rows a batch of events needs loaded before it is applied.
public struct AgentProjectionRowsToLoad: Sendable, Equatable {
    public var itemIDs: Set<String> = []
    /// Turns to load, and whose open items to load.
    public var turnIDs: Set<String> = []
    public var requestIDs: Set<String> = []
    public var taskIDs: Set<String> = []

    public init() {}
}

/// The projection reducer: folds runtime events into items, turns, requests
/// and the session status row.
public enum AgentProjection {
    /// The `threadID` of the main conversation's items.
    public static let mainThreadID = "main"
    /// The longest `doing_now` line.
    public static let maxDoingNowLength = 120

    /// Applies `events`, in order. Events of another session, and events
    /// whose contract version is newer than this build, are skipped.
    public static func apply(_ events: [AgentRuntimeEvent], to state: inout AgentProjectionState) {
        for event in events {
            apply(event, to: &state)
        }
    }

    /// Applies one event. An event without a `session_seq` (one not stored
    /// yet) is given the one after `state.highWater`.
    public static func apply(_ event: AgentRuntimeEvent, to state: inout AgentProjectionState) {
        guard event.sessionID == state.sessionID, !event.isNewerThanThisBuild else { return }
        let seq = event.sessionSeq ?? state.highWater + 1
        state.highWater = max(state.highWater, seq)

        switch event.body {
        case .itemUpserted(let item):
            upsertItem(item, seq: seq, in: &state)
        case .itemDelta(let delta):
            applyDelta(delta, at: event.at, seq: seq, in: &state)
        case .turnStarted(let started):
            // A suggestion is for the message that opens the next turn: any
            // turn that starts makes it stale (crow#1734). One read back from
            // the transcript is older than it, so it stays.
            if started.imported != true { setSuggestion(nil, in: &state) }
            startTurn(started, at: event.at, seq: seq, in: &state)
        case .turnCompleted(let completed):
            completeTurn(completed, at: event.at, seq: seq, in: &state)
        case .requestOpened(let request), .requestResolved(let request):
            upsertRequest(request, seq: seq, in: &state)
        case .taskUpdated(let task):
            upsertTask(task, seq: seq, in: &state)
        case .suggestionUpdated(let suggestion):
            // The latest wins. One that comes while a turn is open is already
            // stale: the operator sent something after it was made.
            if state.status.activeTurnID == nil { setSuggestion(suggestion, in: &state) }
        case .sessionStarted(let started):
            // A runner (re)starting the conversation, or a new conversation
            // (`/clear`): what came before may not be the latest any more.
            setSuggestion(nil, in: &state)
            // What the harness can do, kept so a snapshot carries it to a
            // reader that joins later (crow#1868). The latest start wins.
            setHarness(started.harness, capabilities: started.capabilities, in: &state)
        case .sessionEnded:
            // Its tasks ran in the harness process that ended with it. A
            // runner that stops cleanly ends them itself first; this covers
            // one that crashed, or a session.ended crowd wrote for it.
            endLiveTasks(at: event.at, seq: seq, in: &state)
        case .usageUpdated(let update):
            if let turnID = update.turnID, let context = update.context,
               var turn = state.turns[turnID] {
                turn.context = context
                turn.updatedSessionSeq = seq
                state.turns[turnID] = turn
                state.changes.turnIDs.insert(turnID)
            }
        case .notice, .unknown:
            // Nothing to project. crowd closes a turn a dead runner left
            // open with explicit events of its own.
            break
        }
        refreshStatus(&state)
    }

    /// The rows `events` need in the state before they are applied, beyond
    /// the session's pending requests, which a store always loads.
    public static func rowsToLoad(
        for events: [AgentRuntimeEvent], status: AgentSessionStatus?, latestTurnID: String?
    ) -> AgentProjectionRowsToLoad {
        var rows = AgentProjectionRowsToLoad()
        if let active = status?.activeTurnID { rows.turnIDs.insert(active) }
        if let latestTurnID { rows.turnIDs.insert(latestTurnID) }
        for event in events {
            switch event.body {
            case .itemUpserted(let item):
                rows.itemIDs.insert(item.itemID)
                rows.turnIDs.insert(item.turnID)
            case .itemDelta(let delta):
                rows.itemIDs.insert(delta.itemID)
                rows.turnIDs.insert(delta.turnID)
            case .turnStarted(let started):
                rows.turnIDs.insert(started.turnID)
                if let user = started.userItemID { rows.itemIDs.insert(user) }
            case .turnCompleted(let completed):
                rows.turnIDs.insert(completed.turnID)
            case .requestOpened(let request), .requestResolved(let request):
                rows.requestIDs.insert(request.requestID)
                rows.turnIDs.insert(request.turnID)
            case .usageUpdated(let update):
                if let turnID = update.turnID { rows.turnIDs.insert(turnID) }
            case .taskUpdated(let task):
                rows.taskIDs.insert(task.taskID)
                // A runner's end in the same batch ends its launching call.
                if let item = task.itemID { rows.itemIDs.insert(item) }
            case .sessionStarted, .sessionEnded, .notice, .suggestionUpdated, .unknown:
                break
            }
        }
        return rows
    }

    /// True for an item status that is not final: the item may still change,
    /// and status readers look at it.
    public static func isOpen(_ status: AgentItemStatus) -> Bool {
        switch status {
        case .pending, .running, .waiting: true
        default: false
        }
    }

    // MARK: - Items

    private static func upsertItem(_ item: AgentRuntimeItem, seq: Int64, in state: inout AgentProjectionState) {
        let threadID = item.parentItemID ?? mainThreadID
        if var row = state.items[item.itemID] {
            row.item = item
            row.threadID = threadID
            row.updatedSessionSeq = seq
            state.items[item.itemID] = row
        } else {
            state.itemCount += 1
            state.items[item.itemID] = AgentItemProjection(
                item: item, threadID: threadID, ordinal: state.itemCount,
                createdSessionSeq: seq, updatedSessionSeq: seq)
            state.changes.status = true
        }
        state.changes.itemIDs.insert(item.itemID)
    }

    private static func applyDelta(
        _ delta: AgentRuntimeItemDelta, at: String, seq: Int64, in state: inout AgentProjectionState
    ) {
        let kind: AgentItemKind
        switch delta.stream {
        case .text: kind = .assistantMessage
        case .thinking: kind = .reasoning
        case .unknown: return
        }
        if var row = state.items[delta.itemID] {
            row.item.text = (row.item.text ?? "") + delta.text
            row.updatedSessionSeq = seq
            state.items[delta.itemID] = row
            state.changes.itemIDs.insert(delta.itemID)
            return
        }
        // A delta ahead of the item's first snapshot starts the item.
        let item = AgentRuntimeItem(
            itemID: delta.itemID, turnID: delta.turnID, parentItemID: delta.parentItemID,
            kind: kind, status: .running, startedAt: at, text: delta.text)
        upsertItem(item, seq: seq, in: &state)
    }

    // MARK: - Turns

    private static func turnRow(
        _ turnID: String, status: AgentRunStatus, imported: Bool, seq: Int64, in state: inout AgentProjectionState
    ) -> AgentTurnProjection {
        if let row = state.turns[turnID] { return row }
        state.turnCount += 1
        // An earlier turn read back from the transcript (CROW-1686) is
        // history: it gets its row and its place, but never becomes the turn
        // the status row follows. Until a live turn ends, a switched session
        // reads as it did before the switch: no run status, no completion to
        // flag, no last error.
        if !imported { state.latestTurnID = turnID }
        state.changes.status = true
        return AgentTurnProjection(
            turnID: turnID, status: status, ordinal: state.turnCount,
            createdSessionSeq: seq, updatedSessionSeq: seq)
    }

    private static func startTurn(
        _ started: AgentRuntimeTurnStarted, at: String, seq: Int64, in state: inout AgentProjectionState
    ) {
        var turn = turnRow(started.turnID, status: started.status, imported: started.imported == true, seq: seq, in: &state)
        turn.status = started.status
        turn.userItemID = started.userItemID ?? turn.userItemID
        turn.imported = started.imported ?? turn.imported
        turn.cause = started.cause ?? turn.cause
        turn.startedAt = turn.startedAt ?? at
        turn.updatedSessionSeq = seq
        state.turns[started.turnID] = turn
        state.changes.turnIDs.insert(started.turnID)

        // A turn that started already over (an earlier turn read back from
        // the transcript, CROW-1686) never made the session work.
        guard !started.status.isTerminal, started.imported != true else { return }
        if state.status.activeTurnID == nil, !state.status.isWorkingInBackground {
            // Idle to working: work began when the operator sent the
            // message that opened the turn. A turn that starts while
            // background work kept the session working (a task's end waking
            // the agent) continues that stretch (crow#1696).
            let sentAt = started.userItemID.flatMap { state.items[$0]?.item.startedAt }
            state.status.activityStartedAt = sentAt ?? at
        }
        state.status.activeTurnID = started.turnID
    }

    private static func completeTurn(
        _ completed: AgentRuntimeTurnCompleted, at: String, seq: Int64, in state: inout AgentProjectionState
    ) {
        var turn = turnRow(
            completed.turnID, status: completed.status, imported: completed.imported == true, seq: seq, in: &state)
        turn.status = completed.status
        turn.endedAt = at
        turn.failure = completed.failure
        turn.usage = completed.usage
        turn.durationMs = completed.durationMs
        turn.costUSD = completed.costUSD
        turn.imported = completed.imported ?? turn.imported
        // The result's word on why the turn began outranks the guess made
        // when it started.
        turn.cause = completed.cause ?? turn.cause
        turn.updatedSessionSeq = seq
        state.turns[completed.turnID] = turn
        state.changes.turnIDs.insert(completed.turnID)

        let wasActive = state.status.activeTurnID == completed.turnID
        if wasActive { state.status.activeTurnID = nil }
        // A late completion of an older turn changes that turn's row, not
        // what the status row says about the latest one. Nor does an
        // imported one (see `turnRow`).
        guard completed.imported != true, wasActive || completed.turnID == state.latestTurnID else { return }
        state.status.latestTurnCompletedAt = at
        switch completed.status {
        case .completed:
            state.status.lastErrorClass = nil
            state.status.lastError = nil
            state.status.lastErrorResetAt = nil
        case .failed:
            state.status.lastErrorClass = completed.failure?.failureClass ?? .unclassified
            state.status.lastError = completed.failure?.message
            state.status.lastErrorResetAt = completed.failure?.resetAt
        default:
            break
        }
    }

    // MARK: - Requests

    private static func upsertRequest(
        _ request: AgentRuntimeRequest, seq: Int64, in state: inout AgentProjectionState
    ) {
        if var row = state.requests[request.requestID] {
            row.request = request
            row.updatedSessionSeq = seq
            state.requests[request.requestID] = row
        } else {
            state.requests[request.requestID] = AgentRequestProjection(
                request: request, createdSessionSeq: seq, updatedSessionSeq: seq)
        }
        state.changes.requestIDs.insert(request.requestID)
    }

    // MARK: - Tasks

    private static func upsertTask(_ task: AgentRuntimeTask, seq: Int64, in state: inout AgentProjectionState) {
        if var row = state.tasks[task.taskID] {
            row.task = task
            row.updatedSessionSeq = seq
            state.tasks[task.taskID] = row
        } else {
            state.tasks[task.taskID] = AgentTaskProjection(task: task, createdSessionSeq: seq, updatedSessionSeq: seq)
        }
        state.changes.taskIDs.insert(task.taskID)
    }

    private static func endLiveTasks(at: String, seq: Int64, in state: inout AgentProjectionState) {
        for (id, var row) in state.tasks where row.task.status.isLive {
            row.task.status = .interrupted
            row.task.endedAt = at
            row.updatedSessionSeq = seq
            state.tasks[id] = row
            state.changes.taskIDs.insert(id)
            // The call that launched it (a background command or Monitor, a
            // background subagent) ran until the task ended: it ends with it,
            // as the sidecar's own settleTaskItem does when it sees the end.
            if let itemID = row.task.itemID, var item = state.items[itemID], isOpen(item.item.status) {
                item.item.status = .interrupted
                item.item.progress = nil
                item.item.completedAt = item.item.completedAt ?? at
                item.updatedSessionSeq = seq
                state.items[itemID] = item
                state.changes.itemIDs.insert(itemID)
            }
        }
    }

    /// `tasks` oldest first: by when they started, then by when the session
    /// first saw them.
    public static func ordered(_ tasks: [AgentTaskProjection]) -> [AgentTaskProjection] {
        tasks.sorted { a, b in
            if a.task.startedAt != b.task.startedAt { return a.task.startedAt < b.task.startedAt }
            if a.createdSessionSeq != b.createdSessionSeq { return a.createdSessionSeq < b.createdSessionSeq }
            return a.task.taskID < b.task.taskID
        }
    }

    // MARK: - Request order

    /// `requests` with the one a status row names first: approvals ahead of
    /// questions, then newer ahead of older, then the later one stored.
    public static func orderedPending(_ requests: [AgentRequestProjection]) -> [AgentRequestProjection] {
        requests.sorted { a, b in
            namesFirst(a.request, b.request) ?? (a.createdSessionSeq > b.createdSessionSeq)
        }
    }

    /// The one order every reader of pending requests uses: whether `a` comes
    /// before `b` (approvals ahead of questions, then newer ahead of older),
    /// or nil when neither does and the caller breaks the tie.
    public static func namesFirst(_ a: AgentRuntimeRequest, _ b: AgentRuntimeRequest) -> Bool? {
        if a.kind.isApproval != b.kind.isApproval { return a.kind.isApproval }
        if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
        return nil
    }

    // MARK: - Status row

    /// The status row's suggestion (crow#1734). `refreshStatus` compares the
    /// row with itself after the switch, so a change made in it says so here.
    private static func setSuggestion(_ suggestion: AgentRuntimeSuggestion?, in state: inout AgentProjectionState) {
        guard state.status.promptSuggestion != suggestion else { return }
        state.status.promptSuggestion = suggestion
        state.changes.status = true
    }

    private static func setHarness(
        _ harness: AgentRuntimeHarness, capabilities: AgentRuntimeCapabilities, in state: inout AgentProjectionState
    ) {
        guard state.status.harness != harness || state.status.capabilities != capabilities else { return }
        state.status.harness = harness
        state.status.capabilities = capabilities
        state.changes.status = true
    }

    private static func refreshStatus(_ state: inout AgentProjectionState) {
        let before = state.status
        let activeID = state.status.activeTurnID

        // A running turn waits while one of its requests is pending.
        if let activeID, var turn = state.turns[activeID] {
            let blocked = state.requests.values.contains {
                $0.request.status == .pending && $0.request.turnID == activeID
            }
            if blocked, turn.status == .running {
                turn.status = .waiting
            } else if !blocked, turn.status == .waiting {
                turn.status = .running
            }
            if turn != state.turns[activeID] {
                state.turns[activeID] = turn
                state.changes.turnIDs.insert(activeID)
            }
        }

        var status = state.status
        if let activeID, let turn = state.turns[activeID] {
            status.runStatus = turn.status
        } else if let latest = state.latestTurnID, let turn = state.turns[latest] {
            status.runStatus = turn.status
        }

        let pending = orderedPending(state.requests.values.filter { $0.request.status == .pending })
        status.pendingRequest = pending.first.map {
            AgentPendingRequestSummary(
                requestID: $0.request.requestID, kind: $0.request.kind,
                toolName: $0.request.toolName, createdAt: $0.request.createdAt,
                responseCapability: $0.request.responseCapability)
        }

        let activeItems = activeID.map { id in
            state.items.values.filter { $0.item.turnID == id && isOpen($0.item.status) }
        } ?? []
        // Tasks are independent of turns (crow#1696): a background one keeps
        // running after its turn ends, so the status lists every live one.
        // The store loads every live task before applying events.
        let activity = ordered(state.tasks.values.filter { $0.task.isActivity })
        status.backgroundTasks = activity.map { AgentBackgroundTaskSummary($0.task) }
        // A subagent counts while its task lives, or while the active turn's
        // call that launched it runs (a runner older than the task events
        // sends only the call). The call's id names the task's, so each one
        // counts once. A call runs until its subagent ends, so one already
        // closed means the task's own end is on its way. The store loads a
        // live task's launching call with it.
        var subagents = Set(runningSubagentCalls(activeItems).map(\.item.itemID))
        for row in activity where row.task.kind == .subagent {
            if let call = row.task.itemID.flatMap({ state.items[$0] }), !isOpen(call.item.status) { continue }
            subagents.insert(row.task.itemID ?? "task:\(row.task.taskID)")
        }
        status.runningSubagents = subagents.count

        state.status = status
        state.status.doingNow = doingNow(status: status, activeItems: activeItems)
        if state.status != before { state.changes.status = true }
    }

    /// The subagent calls among `activeItems` still running or waiting.
    private static func runningSubagentCalls(_ activeItems: [AgentItemProjection]) -> [AgentItemProjection] {
        activeItems.filter {
            $0.item.kind == .toolCall && $0.item.toolKind == .task
                && ($0.item.status == .running || $0.item.status == .waiting)
        }
    }

    // MARK: - Doing now

    /// A short line about what the session is doing now, or nil when it is
    /// neither working nor waiting. Never a full command line, which can
    /// hold secrets: a command is named by its program alone. It reads only
    /// the status and `activeItems`, the active turn's open items. With no
    /// turn open, it names the background work that keeps the session
    /// working (crow#1696).
    static func doingNow(status: AgentSessionStatus, activeItems: [AgentItemProjection]) -> String? {
        if let pending = status.pendingRequest {
            if pending.kind.isApproval {
                return capped("Waiting for approval: \(pending.toolName ?? "a tool")")
            }
            return "Waiting for your answer"
        }
        guard status.activeTurnID != nil else { return backgroundLine(status.backgroundTasks) }
        // The turn's own subagents: one left running by an earlier turn
        // doesn't hide what this turn does.
        let subagents = runningSubagentCalls(activeItems).count
        if subagents == 1 { return "Running 1 subagent" }
        if subagents > 1 { return "Running \(subagents) subagents" }

        let todo = inProgressTodo(in: activeItems)
        let current = activeItems
            .filter {
                $0.threadID == mainThreadID
                    && ($0.item.status == .running || $0.item.status == .waiting)
                    && [.toolCall, .assistantMessage, .reasoning].contains($0.item.kind)
            }
            .max { $0.ordinal < $1.ordinal }
        if let current {
            switch current.item.kind {
            case .toolCall: return capped(toolLine(current.item, todo: todo))
            case .reasoning: return "Thinking"
            default: return "Writing"
            }
        }
        return capped(todo ?? "Working")
    }

    /// With no turn open: the background work that keeps the session
    /// working, or nil when none does. "Running 2 subagents", "1 background
    /// command: make", "3 background tasks". A task's description is never
    /// a full command line (``AgentRuntimeTask/description``).
    static func backgroundLine(_ tasks: [AgentBackgroundTaskSummary]) -> String? {
        let working = tasks.filter { $0.kind.keepsSessionWorking }
        guard !working.isEmpty else { return nil }
        let subagents = working.filter { $0.kind == .subagent }.count
        let others = working.filter { $0.kind != .subagent }
        let running = subagents == 1 ? "Running 1 subagent" : "Running \(subagents) subagents"
        if others.isEmpty { return running }
        let noun: (singular: String, plural: String) = switch Set(others.map(\.kind.rawValue)) {
        case [AgentTaskKind.shell.rawValue]: ("command", "commands")
        case [AgentTaskKind.workflow.rawValue]: ("workflow", "workflows")
        default: ("task", "tasks")
        }
        if subagents == 0, others.count == 1 {
            let what = others[0].description.trimmingCharacters(in: .whitespacesAndNewlines)
            return capped(what.isEmpty ? "1 background \(noun.singular)" : "1 background \(noun.singular): \(what)")
        }
        let background = "\(others.count) background \(others.count == 1 ? noun.singular : noun.plural)"
        return subagents == 0 ? background : "\(running) and \(background)"
    }

    /// The in-progress entry of the active turn's newest running main-thread
    /// task list, as its `active_form` when it has one. A list stays running
    /// after its turn ends, and a subagent's after the subagent ends, so
    /// neither names what the session is doing now.
    private static func inProgressTodo(in activeItems: [AgentItemProjection]) -> String? {
        let list = activeItems
            .filter { $0.threadID == mainThreadID && $0.item.kind == .todoList && $0.item.status == .running }
            .max { $0.ordinal < $1.ordinal }
        guard let todo = list?.item.todos?.first(where: { $0.status == .inProgress }) else { return nil }
        return todo.activeForm ?? todo.content
    }

    /// What a tool call does, by its kind, so every harness reads the same
    /// way (crow#1873): a command by its program, a file change or read by
    /// the file's name, a page by its host, an MCP tool as "server: tool".
    /// An item stored without a kind takes its tool name's, as Claude Code
    /// names them (`claudeToolKind`).
    private static func toolLine(_ item: AgentRuntimeItem, todo: String?) -> String {
        let name = item.toolName ?? ""
        let input = item.input
        let path = input?["file_path"]?.stringValue
        switch item.toolKind ?? claudeToolKind(name) {
        case .command:
            if let program = input?["command"]?.stringValue.flatMap(programName) {
                return "Running \(program)"
            }
            return "Running a command"
        case .fileChange:
            return fileLine("Editing", path ?? input?["notebook_path"]?.stringValue)
        case .fileRead:
            return fileLine("Reading", path ?? input?["path"]?.stringValue)
        case .search:
            return "Searching"
        case .web:
            // A fetched or opened page, else a search.
            if let url = input?["url"]?.stringValue {
                if let host = URL(string: url)?.host { return "Fetching \(host)" }
                return "Fetching a page"
            }
            return "Searching the web"
        case .mcp:
            // `mcp__server__tool`, or a Codex dynamic tool's
            // `namespace__tool`.
            let bare = name.hasPrefix("mcp__") ? String(name.dropFirst("mcp__".count)) : name
            let parts = bare.components(separatedBy: "__")
            if parts.count >= 2, !parts[0].isEmpty {
                return "\(parts[0]): \(parts.dropFirst().joined(separator: "__"))"
            }
            return name.isEmpty ? "Working" : "Using \(name)"
        case .task:
            return "Running 1 subagent"
        case .question:
            return "Waiting for your answer"
        default:
            if name == "TodoWrite" { return todo ?? "Updating the task list" }
            return name.isEmpty ? "Working" : "Using \(name)"
        }
    }

    /// Claude Code's kind for a tool name (runtime-events.mjs `toolKind`),
    /// for an item stored without one.
    private static func claudeToolKind(_ name: String) -> AgentToolKind {
        if name.hasPrefix("mcp__") { return .mcp }
        switch name {
        case "Bash", "BashOutput", "KillShell", "KillBash", "PowerShell": return .command
        case "Read", "NotebookRead": return .fileRead
        case "Edit", "Write", "MultiEdit", "NotebookEdit": return .fileChange
        case "Grep", "Glob", "LS": return .search
        case "WebFetch", "WebSearch": return .web
        case "Task", "Agent": return .task
        case "AskUserQuestion": return .question
        default: return .other
        }
    }

    private static func fileLine(_ verb: String, _ path: String?) -> String {
        guard let path, let base = path.split(separator: "/").last, !base.isEmpty else {
            return "\(verb) a file"
        }
        return "\(verb) \(base)"
    }

    /// The program a shell command runs, by its base name: `swift` for
    /// `cd Packages/CrowCore && FOO=1 /usr/bin/swift test`. Never the
    /// arguments.
    static func programName(_ command: String) -> String? {
        let wrappers: Set<String> = ["sudo", "env", "time", "nohup", "exec", "command"]
        for segment in command.components(separatedBy: "&&") {
            let words = segment.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
            var program: Substring?
            for word in words {
                if word.contains("="), !word.hasPrefix("=") { continue }  // FOO=bar
                if wrappers.contains(String(word)) || word.hasPrefix("-") { continue }
                program = word
                break
            }
            guard let program else { continue }
            let trimmed = program.trimmingCharacters(in: CharacterSet(charactersIn: "\"'()"))
            let base = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
            if base.isEmpty || base == "cd" { continue }
            return base
        }
        return nil
    }

    private static func capped(_ line: String) -> String {
        guard line.count > maxDoingNowLength else { return line }
        return String(line.prefix(maxDoingNowLength - 1)) + "…"
    }
}
