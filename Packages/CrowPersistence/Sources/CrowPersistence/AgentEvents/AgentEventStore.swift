import CrowCore
import Foundation

/// The SDK runtime's event store (CROW-1619, ADR 0035): an append-only log of
/// each SDK session's runtime events, and the projections they fold into.
///
/// It lives in `agent-runtime.sqlite`, beside `store.json`. The projections
/// (items, turns, runtime requests, the status row and each session's stream
/// marks) are the source of truth for runtime state. The event log is only a
/// replay window for clients catching up: it is pruned, and a client whose
/// cursor is older than the pruned-through mark takes a snapshot instead.
///
/// - **One transaction per batch.** `append` reserves the command's receipt,
///   stores the new events with the next `session_seq`, folds them into the
///   projections with `AgentProjection.apply` and moves the stream marks, all
///   in one transaction. A failure anywhere rolls all of it back.
/// - **Idempotent.** A command id is applied once: a retry gets the earlier
///   result, or the earlier rejection. An event id is stored once: a runner's
///   resend after a reconnect is skipped.
/// - **Committed batches.** After each commit the stored events are published
///   on `committedBatches()`. A rolled-back batch publishes nothing.
/// - **Deferred.** A store made with `deferred(directory:)` creates no file
///   until `open()` or its first write (crow#1677). Until then it reads as the
///   empty database that file would be.
///
/// The store never reads or writes Claude's JSONL transcript; that stays the
/// conversation record that log sync, handoff and resume read.
public actor AgentEventStore {
    /// The database's file name inside the data directory.
    public static let fileName = "agent-runtime.sqlite"

    /// The database file, or `:memory:`.
    public nonisolated let path: String

    private var db: SQLiteConnection?
    /// A deferred store's directory until its file opens; nil after that, and
    /// for every other store. While it is set, `db` is an empty in-memory
    /// database with the same schema, so reads answer as an empty file would.
    private var deferredDirectory: URL?
    private let retention: AgentEventRetention
    private let now: @Sendable () -> Date
    private var subscribers: [UUID: AsyncStream<AgentCommittedBatch>.Continuation] = [:]
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
    private let decoder = JSONDecoder()

    /// Test hook: `prune` stops after it commits the new pruned-through marks
    /// and before it deletes a row, as a crash there would.
    private var stopPruneBeforeDeleting = false

    func setStopPruneBeforeDeleting(_ stop: Bool) {
        stopPruneBeforeDeleting = stop
    }

    /// A long delete or vacuum runs in steps, so other sessions' appends and
    /// reads get in between. A step commits once it has worked this long or
    /// deleted `stepRows` from one table, whichever is first: time bounds the
    /// reads when the file isn't cached or a row is large, rows bound the pages
    /// its commit writes when it is.
    private var stepTime: Duration = .milliseconds(15)
    private static let stepRows = 400
    /// Rows deleted between two looks at the clock. Few, because a row can be
    /// large: a tool call's item is up to `maxToolItemBytes`.
    private static let chunkRows = 8
    /// How long the store is then left alone, so that several reads in a row,
    /// as opening a session makes, wait for one step and not one each.
    private static let stepPause: Duration = .milliseconds(10)
    /// Test hook: awaited between two steps.
    private var betweenSteps: (@Sendable () async -> Void)?

    /// With `time` zero, a step deletes one `chunkRows`.
    func setSteps(time: Duration, between: (@Sendable () async -> Void)? = nil) {
        stepTime = time
        betweenSteps = between
    }

    /// Opens (creating and migrating if needed) `agent-runtime.sqlite` in
    /// `directory`, or in `AppSupportDirectory.url` beside `store.json` when
    /// `directory` is nil. A nil `directory` inside a test process traps
    /// (ADR 0012): tests pass a temporary directory, or use `inMemory()`.
    public init(
        directory: URL? = nil,
        retention: AgentEventRetention = .standard,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        let dir: URL
        if let directory {
            dir = directory
        } else {
            Self.trapIfOpeningLivePathUnderTests()
            dir = AppSupportDirectory.url
        }
        self.path = dir.appendingPathComponent(Self.fileName).path
        self.retention = retention
        self.now = now
        self.db = try Self.openFile(in: dir)
    }

    private init(deferredIn directory: URL, retention: AgentEventRetention, now: @escaping @Sendable () -> Date) {
        self.path = directory.appendingPathComponent(Self.fileName).path
        self.retention = retention
        self.now = now
        self.deferredDirectory = directory
        // Nil only if SQLite can't open an in-memory database: reads then
        // throw `.closed` until the file opens.
        self.db = try? Self.connect(path: ":memory:")
    }

    /// A store for `agent-runtime.sqlite` in `directory` that creates no file
    /// until `open()` or its first write: `append` or `recordRejection`
    /// (crow#1677). Until then every read answers as an empty database: a
    /// file already in `directory` isn't read before it opens. crowd makes
    /// one at startup and opens it at once when the SDK runtime is on or the
    /// file exists, so a Crow that never turns the runtime on gets no file.
    public static func deferred(
        directory: URL,
        retention: AgentEventRetention = .standard,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> AgentEventStore {
        AgentEventStore(deferredIn: directory, retention: retention, now: now)
    }

    /// Whether the database file is open: false while a deferred store waits
    /// for its file, and after `close()`.
    public var isOpen: Bool { db != nil && deferredDirectory == nil }

    /// After `close()`. A deferred store isn't closed.
    private var isClosed: Bool { db == nil && deferredDirectory == nil }

    /// Opens a deferred store's file, creating and migrating it. Does nothing
    /// when the file is open already. Throws `.closed` after `close()`, or why
    /// the file won't open; a deferred store that can't open stays deferred,
    /// and the next call tries again.
    public func open() throws {
        guard let directory = deferredDirectory else {
            if isClosed { throw AgentEventStoreError.closed }
            return
        }
        let file = try Self.openFile(in: directory)
        // The stand-in is empty: every write opens the file first.
        db?.close()
        db = file
        deferredDirectory = nil
    }

    private static func openFile(in directory: URL) throws -> SQLiteConnection {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent(fileName).path
        restrictToOwner(path)
        return try connect(path: path)
    }

    private init(memoryWithRetention retention: AgentEventRetention, now: @escaping @Sendable () -> Date) throws {
        self.path = ":memory:"
        self.retention = retention
        self.now = now
        self.db = try Self.connect(path: ":memory:")
    }

    /// A private in-memory store, for tests and for callers that need no file.
    public static func inMemory(
        retention: AgentEventRetention = .standard,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws -> AgentEventStore {
        try AgentEventStore(memoryWithRetention: retention, now: now)
    }

    private static func connect(path: String) throws -> SQLiteConnection {
        do {
            let db = try SQLiteConnection(path: path)
            try AgentEventStoreSchema.open(db, inMemory: path == ":memory:")
            return db
        } catch let error as SQLiteError {
            throw AgentEventStoreError.sqlite(error)
        }
    }

    /// The database holds full tool inputs (file contents, command lines), so
    /// it is owner-only, like `store.json`. SQLite gives the `-wal` and `-shm`
    /// files the database file's mode, so creating that file 0600 before
    /// SQLite opens it covers them; files an earlier run left are narrowed.
    private static func restrictToOwner(_ path: String) {
        let files = FileManager.default
        if !files.fileExists(atPath: path) {
            files.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        for file in [path, path + "-wal", path + "-shm"] where files.fileExists(atPath: file) {
            try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        }
    }

    private static func trapIfOpeningLivePathUnderTests() {
        guard TestProcess.isRunning else { return }
        fatalError("""
            AgentEventStore() was opened on the LIVE data directory \
            (\(AppSupportDirectory.url.appendingPathComponent(fileName).path)) under a test \
            process. Pass a temporary `directory:` or use `AgentEventStore.inMemory()`. \
            See ADR 0012.
            """)
    }

    /// Closes the database and ends every `committedBatches()` stream. crowd
    /// calls it before it exits or re-execs. Later calls throw `.closed`.
    public func close() {
        db?.close()
        db = nil
        deferredDirectory = nil
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
    }

    /// The schema version of the open database (`PRAGMA user_version`).
    public func schemaVersion() throws -> Int {
        try withDB { db in Int(try db.first("PRAGMA user_version") { $0.int(0) } ?? 0) }
    }

    // MARK: - Committed batches

    /// A stream of every batch committed from now on, for any number of
    /// consumers; it ends when the store closes.
    ///
    /// Each stream holds at most `bufferingNewest` batches its consumer hasn't
    /// read, so a consumer that stalls can't grow crowd's memory without end.
    /// One that falls further behind loses the oldest. It sees the gap in a
    /// session's `session_seq` and reads what it missed with
    /// `events(session:after:)`.
    public func committedBatches(bufferingNewest limit: Int = 256) -> AsyncStream<AgentCommittedBatch> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: AgentCommittedBatch.self, bufferingPolicy: .bufferingNewest(max(1, limit)))
        guard !isClosed else {
            continuation.finish()
            return stream
        }
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    private func publish(_ batch: AgentCommittedBatch) {
        for continuation in subscribers.values { continuation.yield(batch) }
    }

    // MARK: - Writes

    /// Stores `events` for `session` in one transaction, and returns what it
    /// stored.
    ///
    /// With a `command`, its receipt is reserved first: a command id already
    /// accepted returns the earlier result and writes nothing, and one already
    /// rejected throws `.commandRejected` with the earlier error. A command id
    /// another session already used throws `.commandSessionMismatch`. Events whose
    /// id is already stored (or older than the newest stored from their
    /// runner) are skipped. Each new event gets the session's next
    /// `session_seq`, every event is applied to the projections, and the
    /// stream marks move. An event of another session, or one with a newer
    /// contract version, fails the batch, and a failure rolls back all of it.
    ///
    /// A runner's events must come in `runner_seq` order. Gaps are fine: a
    /// runner replaying its journal skips snapshots a later one replaced. But
    /// a batch that failed must be appended again before anything later from
    /// its runner. The per-runner cursor is a high-water mark, so an event
    /// stored ahead of an earlier one would make that one a duplicate when it
    /// is resent. `AgentEventBatcher` keeps to this.
    @discardableResult
    public func append(
        session: UUID, events inputs: [AgentEventInput], command: AgentCommand? = nil
    ) throws -> AgentAppendResult {
        if let command, command.sessionID != session {
            throw AgentEventStoreError.commandSessionMismatch(commandID: command.id)
        }
        try open()
        let storedAt = now()
        let result = try withDB { db in
            try db.transaction(immediate: true) {
                try appendInTransaction(db, session: session, inputs: inputs, command: command, storedAt: storedAt)
            }
        }
        if !result.stored.isEmpty {
            publish(AgentCommittedBatch(
                sessionID: session, commandID: command?.id, events: result.stored,
                highWater: result.highWater, status: result.status))
        }
        return result
    }

    private func appendInTransaction(
        _ db: SQLiteConnection, session: UUID, inputs: [AgentEventInput], command: AgentCommand?,
        storedAt: Date
    ) throws -> AgentAppendResult {
        let sessionKey = session.uuidString
        if let command {
            if let earlier = try readReceipt(db, command.id) {
                // A command id names one command of one session: another
                // session reusing it gets neither the result nor the error.
                guard earlier.sessionID == session else {
                    throw AgentEventStoreError.commandSessionMismatch(commandID: command.id)
                }
                switch earlier.status {
                case .rejected:
                    throw AgentEventStoreError.commandRejected(
                        commandID: command.id, error: earlier.error ?? "rejected")
                case .accepted:
                    let marks = try readStream(db, session)
                    return AgentAppendResult(
                        sessionID: session, stored: [], duplicateEventIDs: [],
                        replayedReceipt: earlier,
                        resultSessionSeq: earlier.resultSessionSeq ?? marks.highWater,
                        highWater: marks.highWater,
                        status: try readStatus(db, session)?.status ?? AgentSessionStatus(sessionID: session))
                }
            }
            try db.run("""
                INSERT INTO agent_command_receipts
                    (command_id, session_id, command_type, accepted_at, status)
                VALUES (?, ?, ?, ?, 'accepted')
                """, [.text(command.id), .text(sessionKey), .text(command.type),
                      .double(storedAt.timeIntervalSince1970)])
        }

        let marks = try readStream(db, session)
        var highWater = marks.highWater
        let statusRow = try readStatus(db, session)
        var state = try loadState(
            db, session: session, events: inputs.map(\.event), statusRow: statusRow, highWater: highWater)

        var stored: [AgentStoredEvent] = []
        var duplicates: [String] = []
        var seenInBatch: Set<String> = []
        var cursors: [String: Int64] = [:]
        var cursorEventIDs: [String: String] = [:]

        for input in inputs {
            let event = input.event
            guard event.sessionID == session else {
                throw AgentEventStoreError.sessionMismatch(
                    eventID: input.eventID, expected: session, found: event.sessionID)
            }
            guard !event.isNewerThanThisBuild else {
                throw AgentEventStoreError.newerContractVersion(eventID: input.eventID, version: event.v)
            }
            let alreadyStored = try seenInBatch.contains(input.eventID) || isStored(db, input.eventID)
            if alreadyStored {
                duplicates.append(input.eventID)
                continue
            }
            if let runnerID = input.runnerID, let runnerSeq = event.runnerSeq {
                let newest = try cursors[runnerID] ?? db.first(
                    "SELECT last_runner_seq FROM agent_runner_cursors WHERE runner_id = ?",
                    [.text(runnerID)]) { $0.int(0) } ?? 0
                cursors[runnerID] = newest
                if runnerSeq <= newest {
                    duplicates.append(input.eventID)
                    continue
                }
                cursors[runnerID] = runnerSeq
                cursorEventIDs[runnerID] = input.eventID
            }
            seenInBatch.insert(input.eventID)

            highWater += 1
            var storedEvent = event
            storedEvent.sessionSeq = highWater
            let refs = Self.refs(of: event.body)
            try db.run("""
                INSERT INTO agent_events
                    (session_id, session_seq, event_id, runner_id, runner_seq, command_id,
                     turn_id, item_id, type, v, occurred_at, stored_at, payload_json)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [
                    .text(sessionKey), .int(highWater), .text(input.eventID), .text(input.runnerID),
                    .int(event.runnerSeq), .text(command?.id), .text(refs.turnID), .text(refs.itemID),
                    .text(event.type.rawValue), .int(Int64(event.v)), .text(event.at),
                    .double(storedAt.timeIntervalSince1970), .text(try encodePayload(event.body)),
                ])
            storedEvent.seq = db.lastInsertRowID
            stored.append(AgentStoredEvent(eventID: input.eventID, commandID: command?.id, event: storedEvent))
        }

        if let command {
            try db.run(
                "UPDATE agent_command_receipts SET result_session_seq = ? WHERE command_id = ?",
                [.int(highWater), .text(command.id)])
        }
        guard !stored.isEmpty else {
            // Nothing new: the projections and marks stay as they are.
            return AgentAppendResult(
                sessionID: session, stored: [], duplicateEventIDs: duplicates, replayedReceipt: nil,
                resultSessionSeq: highWater, highWater: highWater,
                status: statusRow?.status ?? AgentSessionStatus(sessionID: session))
        }

        state.changes = AgentProjectionChanges()
        AgentProjection.apply(stored.map(\.event), to: &state)
        try writeProjections(db, state: state, storedAt: storedAt)

        for (runnerID, runnerSeq) in cursors {
            guard let eventID = cursorEventIDs[runnerID] else { continue }
            try db.run("""
                INSERT INTO agent_runner_cursors (runner_id, session_id, last_runner_seq, last_event_id, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(runner_id) DO UPDATE SET
                    session_id = excluded.session_id, last_runner_seq = excluded.last_runner_seq,
                    last_event_id = excluded.last_event_id, updated_at = excluded.updated_at
                """, [.text(runnerID), .text(sessionKey), .int(runnerSeq), .text(eventID),
                      .double(storedAt.timeIntervalSince1970)])
        }

        try db.run("""
            INSERT INTO agent_streams (session_id, high_water, pruned_through, updated_at)
            VALUES (?, ?, 0, ?)
            ON CONFLICT(session_id) DO UPDATE SET
                high_water = excluded.high_water, updated_at = excluded.updated_at
            """, [.text(sessionKey), .int(highWater), .double(storedAt.timeIntervalSince1970)])

        return AgentAppendResult(
            sessionID: session, stored: stored, duplicateEventIDs: duplicates, replayedReceipt: nil,
            resultSessionSeq: highWater, highWater: highWater, status: state.status)
    }

    /// Stores a `rejected` receipt for `command`, so a retry of it keeps
    /// failing with `error`. A command id that already has a receipt keeps
    /// it; that receipt is returned, unless it belongs to another session,
    /// which throws `commandSessionMismatch`.
    @discardableResult
    public func recordRejection(command: AgentCommand, error: String) throws -> AgentCommandReceipt {
        try open()
        let at = now()
        return try withDB { db in
            try db.transaction(immediate: true) {
                if let earlier = try readReceipt(db, command.id) {
                    guard earlier.sessionID == command.sessionID else {
                        throw AgentEventStoreError.commandSessionMismatch(commandID: command.id)
                    }
                    return earlier
                }
                try db.run("""
                    INSERT INTO agent_command_receipts
                        (command_id, session_id, command_type, accepted_at, status, error)
                    VALUES (?, ?, ?, ?, 'rejected', ?)
                    """, [.text(command.id), .text(command.sessionID.uuidString), .text(command.type),
                          .double(at.timeIntervalSince1970), .text(error)])
                return AgentCommandReceipt(
                    commandID: command.id, sessionID: command.sessionID, commandType: command.type,
                    acceptedAt: Date(timeIntervalSince1970: at.timeIntervalSince1970),
                    resultSessionSeq: nil, status: .rejected, error: error)
            }
        }
    }

    // MARK: - Reads

    /// Up to `limit` events of `session` after `session_seq` `after`, and no
    /// more than `maxBytes` of payload (but always at least one event), with
    /// the stream marks, read in one transaction. A cursor older than the
    /// pruned-through mark gets `snapshotRequired` and no events.
    public func events(
        session: UUID, after: Int64 = 0, limit: Int = 500, maxBytes: Int = 1_048_576
    ) throws -> AgentEventPage {
        try withDB { db in
            try db.transaction(immediate: false) {
                let marks = try readStream(db, session)
                if after < marks.prunedThrough {
                    return AgentEventPage(
                        events: [], highWater: marks.highWater, prunedThrough: marks.prunedThrough,
                        snapshotRequired: true, hasMore: false)
                }
                var events: [AgentRuntimeEvent] = []
                var bytes = 0
                var hasMore = false
                try db.query("""
                    SELECT seq, session_seq, runner_seq, type, v, occurred_at, payload_json
                    FROM agent_events WHERE session_id = ? AND session_seq > ?
                    ORDER BY session_seq LIMIT ?
                    """, [.text(session.uuidString), .int(after), .int(Int64(max(limit, 0)) + 1)]) { row in
                    guard !hasMore else { return }
                    let size = row.byteCount(6)
                    if events.count >= limit || (!events.isEmpty && bytes + size > maxBytes) {
                        hasMore = true
                        return
                    }
                    bytes += size
                    events.append(try decodeEvent(row, session: session))
                }
                return AgentEventPage(
                    events: events, highWater: marks.highWater, prunedThrough: marks.prunedThrough,
                    snapshotRequired: false, hasMore: hasMore)
            }
        }
    }

    /// The session's state from the projections, read in one transaction:
    /// the status row, the pending requests, and one thread's newest items
    /// before `beforeOrdinal` (up to `itemLimit`, and `maxBytes` of payload
    /// but at least one), with the high-water mark they reflect.
    ///
    /// `thread` is the main conversation by default, or a subagent's thread:
    /// the item id of the task tool call that launched it (crow#1732). Each
    /// thread pages on its own, so a subagent's items never push the main
    /// conversation's first prompts out of its page. Nil pages every
    /// thread's items together, for tests and tools that read them all.
    ///
    /// The main conversation's newest page also carries the current task
    /// list, wherever it sits. Any thread's newest page carries each open
    /// request's tool call and the calls above it, wherever they sit, with
    /// their turns: a reader of the page shows what a subagent asks to run,
    /// and which subagent asks, without loading its thread. Every page
    /// carries the tasks a reader of it needs (crow#1698): the live ones, and
    /// the ended ones its items, or those calls, launched or its turns woke
    /// on.
    ///
    /// With `carryOpen`, the main conversation's newest page also carries
    /// what is still at work above it (`openItems`), so a small page leaves
    /// no running call out.
    public func snapshot(
        session: UUID, thread: String? = AgentProjection.mainThreadID, itemLimit: Int = 200,
        beforeOrdinal: Int64? = nil, maxBytes: Int = 1_048_576, carryOpen: Bool = false
    ) throws -> AgentSessionSnapshot {
        try withDB { db in
            try db.transaction(immediate: false) {
                let key = session.uuidString
                let marks = try readStream(db, session)
                let status = try readStatus(db, session)?.status
                let open = try readPendingRequests(db, session)
                var items: [AgentItemProjection] = []
                var bytes = 0
                var hasMore = false
                // `agent_items_thread_ordinal` serves the one-thread read.
                let threadClause = thread == nil ? "" : " AND thread_id = ?"
                var values: [SQLiteValue] = [.text(key)]
                if let thread { values.append(.text(thread)) }
                values += [.int(beforeOrdinal ?? Int64.max), .int(Int64(max(itemLimit, 0)) + 1)]
                try db.query("""
                    SELECT \(Self.itemColumns) FROM agent_items
                    WHERE session_id = ?\(threadClause) AND ordinal < ? ORDER BY ordinal DESC LIMIT ?
                    """, values) { row in
                    guard !hasMore else { return }
                    let size = row.byteCount(5)
                    if items.count >= itemLimit || (!items.isEmpty && bytes + size > maxBytes) {
                        hasMore = true
                        return
                    }
                    bytes += size
                    items.append(try decodeItem(row))
                }
                items.reverse()
                let (requestItems, requestFileCounts) = beforeOrdinal == nil
                    ? try readRequestChains(db, session, open.map(\.request), held: items) : ([], [:])
                let openItems = carryOpen && hasMore && beforeOrdinal == nil && thread == AgentProjection.mainThreadID
                    ? try readOpenItems(
                        db, session, activeTurn: status?.activeTurnID,
                        before: items.first?.ordinal ?? Int64.max, except: Set(requestItems.map(\.item.itemID)))
                    : []
                let beside = requestItems + openItems
                var turns: [AgentTurnProjection] = []
                for turnID in Set((items + beside).map(\.item.turnID)) {
                    if let turn = try readTurn(db, session, turnID) { turns.append(turn) }
                }
                turns.sort { $0.ordinal < $1.ordinal }
                var taskList: AgentItemProjection?
                if beforeOrdinal == nil, thread == nil || thread == AgentProjection.mainThreadID {
                    try db.query("""
                        SELECT \(Self.itemColumns) FROM agent_items
                        WHERE session_id = ? AND \(AgentEventStoreSchema.isMainTaskList)
                        ORDER BY updated_session_seq DESC, ordinal DESC LIMIT 1
                        """, [.text(key)]) { row in
                        taskList = try decodeItem(row)
                    }
                }
                let tasks = try readPageTasks(
                    db, session,
                    launchedBy: Set((items + beside).map(\.item.itemID)),
                    wokeFor: Set(turns.compactMap { $0.cause?.taskID })).map(\.task)
                return AgentSessionSnapshot(
                    sessionID: session, status: status, openRequests: open.map(\.request), items: items,
                    turns: turns, hasMoreBefore: hasMore, snapshotSessionSeq: marks.highWater,
                    prunedThrough: marks.prunedThrough, taskList: taskList, tasks: tasks, threadID: thread,
                    requestItems: requestItems, requestFileCounts: requestFileCounts,
                    totalTokens: beforeOrdinal == nil ? try readTotalTokens(db, session) : nil,
                    openItems: openItems)
            }
        }
    }

    /// Every session's status row with its stream marks, for a cold load.
    public func statusRows() throws -> [AgentStoredStatusRow] {
        try withDB { db in
            try db.transaction(immediate: false) { try readStatusRows(db) }
        }
    }

    /// How many turns each session has taken (crow#1911), or only `session`.
    /// A session with none has no entry.
    public func turnCounts(session: UUID? = nil) throws -> [UUID: Int] {
        try withDB { db in
            var counts: [UUID: Int] = [:]
            try db.query(
                "SELECT session_id, turn_count FROM agent_session_status WHERE turn_count > 0"
                    + (session == nil ? "" : " AND session_id = ?"),
                session.map { [.text($0.uuidString)] } ?? []) { row in
                if let id = UUID(uuidString: row.text(0)) { counts[id] = Int(row.int(1)) }
            }
            return counts
        }
    }

    /// Everything crowd rebuilds its view of SDK sessions from after a
    /// restart, read from the projections alone in one transaction.
    public func coldLoad() throws -> AgentEventStoreColdState {
        try withDB { db in
            try db.transaction(immediate: false) {
                let rows = try readStatusRows(db)
                var pending: [UUID: [AgentRequestProjection]] = [:]
                try db.query("""
                    SELECT session_id, payload_json, created_session_seq, updated_session_seq
                    FROM agent_runtime_requests WHERE status = 'pending'
                    """) { row in
                    guard let session = UUID(uuidString: row.text(0)) else { return }
                    pending[session, default: []].append(try decodeRequest(row, from: 1))
                }
                return AgentEventStoreColdState(
                    rows: rows,
                    pendingRequests: pending.mapValues { AgentProjection.orderedPending($0).map(\.request) })
            }
        }
    }

    /// The session's pending requests, the one the status row names first.
    public func pendingRequests(session: UUID) throws -> [AgentRuntimeRequest] {
        try withDB { db in try readPendingRequests(db, session).map(\.request) }
    }

    /// Whether the store holds any item of `session`, so its timeline has
    /// something to draw. crowd asks before a runner's start: only a session
    /// with none has its earlier turns read back from the transcript
    /// (CROW-1686). Items are kept when old events are pruned.
    public func hasItems(session: UUID) throws -> Bool {
        try withDB { db in
            try db.first(
                "SELECT 1 FROM agent_items WHERE session_id = ? LIMIT 1",
                [.text(session.uuidString)]) { _ in true } ?? false
        }
    }

    /// The session's tool calls to any of `names`, oldest first (crow#1818):
    /// crowd reads back the wakeups and crons a runner's Claude Code armed
    /// before a restart. Items are kept when old events are pruned.
    public func toolCalls(session: UUID, named names: [String]) throws -> [AgentRuntimeItem] {
        guard !names.isEmpty else { return [] }
        return try withDB { db in
            var items: [AgentRuntimeItem] = []
            let marks = Array(repeating: "?", count: names.count).joined(separator: ", ")
            try db.query("""
                SELECT \(Self.itemColumns) FROM agent_items
                WHERE session_id = ? AND kind = 'tool_call'
                  AND json_extract(payload_json, '$.tool_name') IN (\(marks))
                ORDER BY ordinal
                """, [.text(session.uuidString)] + names.map { .text($0) }) { row in
                items.append(try decodeItem(row).item)
            }
            return items
        }
    }

    /// The session's tasks (crow#1695), oldest first: only the running ones
    /// unless `includeEnded`. Ambient tasks are included; `isActivity` tells
    /// them apart.
    public func tasks(session: UUID, includeEnded: Bool = false) throws -> [AgentRuntimeTask] {
        try withDB { db in
            try db.transaction(immediate: false) {
                try readTasks(db, session, liveOnly: !includeEnded).map(\.task)
            }
        }
    }

    /// What restart recovery (crow#1625) needs about `session`, read in one
    /// transaction: the status row, the newest `turnLimit` turns (newest
    /// first), the pending requests, every request of the newest turn, and the
    /// active turn's open items.
    public func recoveryView(session: UUID, turnLimit: Int = 20) throws -> AgentRecoveryView {
        try withDB { db in
            try db.transaction(immediate: false) {
                let key = session.uuidString
                let status = try readStatus(db, session)?.status
                var turns: [AgentTurnProjection] = []
                try db.query(
                    "SELECT payload_json FROM agent_turns WHERE session_id = ? ORDER BY ordinal DESC LIMIT ?",
                    [.text(key), .int(Int64(max(turnLimit, 1)))]) { row in
                    turns.append(try decode(AgentTurnProjection.self, row.text(0)))
                }
                var latestRequests: [AgentRuntimeRequest] = []
                if let latest = turns.first {
                    try db.query("""
                        SELECT payload_json, created_session_seq, updated_session_seq
                        FROM agent_runtime_requests WHERE session_id = ? AND turn_id = ?
                        ORDER BY created_session_seq
                        """, [.text(key), .text(latest.turnID)]) { row in
                        latestRequests.append(try decodeRequest(row, from: 0).request)
                    }
                }
                var openItems: [AgentItemProjection] = []
                if let active = status?.activeTurnID {
                    try db.query("""
                        SELECT \(Self.itemColumns) FROM agent_items
                        WHERE session_id = ? AND turn_id = ? AND status IN ('pending', 'running', 'waiting')
                        ORDER BY ordinal
                        """, [.text(key), .text(active)]) { row in
                        openItems.append(try decodeItem(row))
                    }
                }
                return AgentRecoveryView(
                    sessionID: session, status: status, recentTurns: turns,
                    pendingRequests: try readPendingRequests(db, session).map(\.request),
                    latestTurnRequests: latestRequests, openItems: openItems)
            }
        }
    }

    /// The command id's receipt, if it has one.
    public func receipt(commandID: String) throws -> AgentCommandReceipt? {
        try withDB { db in try readReceipt(db, commandID) }
    }

    /// The id of the newest event stored from `runnerID`, so a reattaching
    /// runner resends only what came after it. It survives pruning. Nothing
    /// before it is missing, as long as appends keep `append`'s ordering rule.
    public func lastEventID(runnerID: String) throws -> String? {
        try withDB { db in
            try db.first(
                "SELECT last_event_id FROM agent_runner_cursors WHERE runner_id = ?",
                [.text(runnerID)]) { $0.text(0) }
        }
    }

    /// The session's high-water and pruned-through marks.
    public func streamMarks(session: UUID) throws -> (highWater: Int64, prunedThrough: Int64) {
        try withDB { db in try readStream(db, session) }
    }

    // MARK: - Retention

    /// Prunes the event log and old receipts, and deletes the rows of
    /// sessions that are gone from Crow.
    ///
    /// - For each session it keeps the events of the last `eventAge` and at
    ///   least the newest `minimumEventsPerSession`. The new pruned-through
    ///   marks are committed before any event is deleted, so a reader never
    ///   replays across a gap: it sees the mark and takes a snapshot.
    /// - Receipts older than `receiptAge` are deleted, whether or not their
    ///   events were.
    /// - With `liveSessionIDs`, every row of a session not in it is deleted, as
    ///   `deleteSession` does. An empty set deletes nothing, so a `store.json`
    ///   that failed to load can't wipe the projections.
    /// - Then `PRAGMA incremental_vacuum` returns the free pages.
    ///
    /// Everything that grows with a session's length, or with how many are
    /// gone, runs in steps, and the store serves other calls between any two,
    /// also when each belongs to another session. Throws `CancellationError` when
    /// its task is cancelled between two steps; the next prune finishes.
    @discardableResult
    public func prune(liveSessionIDs: Set<UUID>? = nil) async throws -> AgentPruneReport {
        try await prune { liveSessionIDs }
    }

    /// As above, but asks for the live sessions itself, after it has listed
    /// those it holds rows of. The other way round, a session that starts in
    /// between looks gone, and its first events are deleted.
    @discardableResult
    func prune(liveSessionIDs: @Sendable () async -> Set<UUID>?) async throws -> AgentPruneReport {
        let at = now()
        let eventCutoff = at.addingTimeInterval(-retention.eventAge).timeIntervalSince1970
        let receiptCutoff = at.addingTimeInterval(-retention.receiptAge).timeIntervalSince1970
        var report = AgentPruneReport()
        let known = try withDB { try knownSessions($0) }
        if let live = await liveSessionIDs(), !live.isEmpty {
            for session in known where !live.contains(session) {
                try await deleteSession(session)
                report.sessionsDeleted.append(session)
                // Many short sessions, each gone in one step, would otherwise
                // hold the store for as long as one long session.
                try await pauseBetweenSteps()
            }
            report.sessionsDeleted.sort { $0.uuidString < $1.uuidString }
        }

        // 1. The new marks, committed on their own.
        try withDB { db in
            try db.transaction(immediate: true) {
                var streams: [(session: String, highWater: Int64, prunedThrough: Int64)] = []
                try db.query("SELECT session_id, high_water, pruned_through FROM agent_streams") { row in
                    streams.append((row.text(0), row.int(1), row.int(2)))
                }
                for stream in streams {
                    let byCount = stream.highWater - retention.minimumEventsPerSession
                    // Below the oldest event young enough to keep; everything if none is.
                    let firstRecent = try db.first("""
                        SELECT MIN(session_seq) FROM agent_events WHERE session_id = ? AND stored_at >= ?
                        """, [.text(stream.session), .double(eventCutoff)]) { $0.optionalInt(0) } ?? nil
                    let byAge = firstRecent.map { $0 - 1 } ?? stream.highWater
                    let mark = min(byCount, byAge)
                    guard mark > stream.prunedThrough else { continue }
                    try db.run(
                        "UPDATE agent_streams SET pruned_through = ?, updated_at = ? WHERE session_id = ?",
                        [.int(mark), .double(at.timeIntervalSince1970), .text(stream.session)])
                    if let session = UUID(uuidString: stream.session) { report.prunedThrough[session] = mark }
                }
            }
        }
        if stopPruneBeforeDeleting { return report }

        // 2. Rows at or below each mark (also any an interrupted prune left).
        var marked: [String] = []
        try withDB { db in
            try db.query("SELECT session_id FROM agent_streams WHERE pruned_through > 0") { marked.append($0.text(0)) }
        }
        while !marked.isEmpty {
            report.eventsDeleted += try deleteMarkedEventsStep(&marked)
            try await pauseBetweenSteps()
        }
        try withDB { db in
            try db.run("DELETE FROM agent_command_receipts WHERE accepted_at < ?", [.double(receiptCutoff)])
            report.receiptsDeleted = db.changes
        }
        while try !vacuumStep() { try await pauseBetweenSteps() }
        return report
    }

    /// Deletes every row of `session` (events, receipts, projections, marks
    /// and runner cursors), and returns once they are gone.
    ///
    /// A long session takes many steps, each its own transaction, so a reader
    /// can meet it half deleted:
    /// - The first step moves the pruned-through mark up to the high-water
    ///   mark, so no reader replays across the events that are going.
    /// - The status row, runner cursors and marks go last, in the transaction
    ///   that finds nothing else left. Until then an event that arrives is
    ///   stored as for any session, and is deleted with the rest.
    /// - So a delete cut short, by a crash or a cancelled task, leaves the
    ///   marks. The next `prune` finds the session by them and finishes.
    public func deleteSession(_ session: UUID) async throws {
        while try !deleteStep(session) { try await pauseBetweenSteps() }
    }

    private func pauseBetweenSteps() async throws {
        await betweenSteps?()
        try await Task.sleep(for: Self.stepPause)
    }

    /// One step of `deleteSession`. Returns whether the session is gone.
    private func deleteStep(_ session: UUID) throws -> Bool {
        let deadline = ContinuousClock.now + stepTime
        let key = SQLiteValue.text(session.uuidString)
        return try withDB { db in
            try db.transaction(immediate: true) {
                try db.run("""
                    UPDATE agent_streams SET pruned_through = high_water
                    WHERE session_id = ? AND pruned_through < high_water
                    """, [key])
                for (table, order) in Self.sessionRowTables {
                    let step = try deleteRows(
                        db, table, where: "session_id = ?", [key], orderedBy: order, until: deadline)
                    guard step.finished else { return false }
                }
                for table in Self.sessionMarkTables {
                    try db.run("DELETE FROM \(table) WHERE session_id = ?", [key])
                }
                return true
            }
        }
    }

    /// One step of deleting the events at or below each session's mark.
    /// Removes from `sessions` those with none left, and returns how many
    /// events it deleted. It reads each mark again: between two steps the
    /// session may have gone, and its numbering with it.
    private func deleteMarkedEventsStep(_ sessions: inout [String]) throws -> Int {
        let deadline = ContinuousClock.now + stepTime
        var left = sessions
        var deleted = 0
        try withDB { db in
            try db.transaction(immediate: true) {
                while let session = left.last {
                    let step = try deleteRows(db, "agent_events", where: """
                        session_id = ?1 AND session_seq <=
                            (SELECT pruned_through FROM agent_streams WHERE session_id = ?1)
                        """, [.text(session)], orderedBy: "session_seq", until: deadline)
                    deleted += step.deleted
                    guard step.finished else { return }
                    left.removeLast()
                    if ContinuousClock.now >= deadline { return }
                }
            }
        }
        sessions = left
        return deleted
    }

    /// Deletes the rows of `table` that match, in `order` (the order they were
    /// written where there is one, so a step stays on few pages), until none
    /// is left, `deadline` has passed or it deleted `stepRows`. It always
    /// deletes `chunkRows` if there are any.
    private func deleteRows(
        _ db: SQLiteConnection, _ table: String, where match: String, _ values: [SQLiteValue],
        orderedBy order: String, until deadline: ContinuousClock.Instant
    ) throws -> (deleted: Int, finished: Bool) {
        var deleted = 0
        while true {
            try db.run("""
                DELETE FROM \(table) WHERE rowid IN
                    (SELECT rowid FROM \(table) WHERE \(match) ORDER BY \(order) LIMIT \(Self.chunkRows))
                """, values)
            deleted += db.changes
            if db.changes < Self.chunkRows { return (deleted, true) }
            if deleted >= Self.stepRows || ContinuousClock.now >= deadline { return (deleted, false) }
        }
    }

    /// Returns free pages to the disk until none is left or a step's time is
    /// up. Returns whether it is finished.
    private func vacuumStep() throws -> Bool {
        let deadline = ContinuousClock.now + stepTime
        return try withDB { db in
            func freePages() throws -> Int64 { try db.first("PRAGMA freelist_count") { $0.int(0) } ?? 0 }
            var free = try freePages()
            guard free > 0 else { return true }
            return try db.transaction(immediate: true) {
                repeat {
                    try db.run("PRAGMA incremental_vacuum(64)")
                    let left = try freePages()
                    // None left, or a file that can't be vacuumed this way.
                    if left == 0 || left >= free { return true }
                    free = left
                } while ContinuousClock.now < deadline
                return false
            }
        }
    }

    /// Prunes now, then every `interval` until the calling task is cancelled.
    /// `liveSessionIDs` names the sessions Crow still has, read afresh each
    /// time; nil keeps every session's rows. Builds any missing index first.
    public func runMaintenance(
        every interval: Duration = .seconds(600),
        liveSessionIDs: @escaping @Sendable () async -> Set<UUID>?
    ) async {
        while !Task.isCancelled, !isClosed {
            await buildMissingQueryIndexes()
            if Task.isCancelled { return }
            do {
                let report = try await prune(liveSessionIDs: liveSessionIDs)
                if report.eventsDeleted > 0 || report.receiptsDeleted > 0 || !report.sessionsDeleted.isEmpty {
                    CrowLog.info("[AgentEventStore] pruned \(report.eventsDeleted) events, "
                        + "\(report.receiptsDeleted) receipts, \(report.sessionsDeleted.count) gone sessions")
                }
            } catch is CancellationError {
                return
            } catch {
                CrowLog.info("[AgentEventStore] prune failed: \(error)")
            }
            try? await Task.sleep(for: interval)
        }
    }

    // MARK: - Query indexes

    /// Builds the `queryIndexes` this file lacks, as one made by an older
    /// crowd does. Returns the names of those it built: none once they are
    /// there.
    ///
    /// Call it after startup. Every SDK session waits while this actor is
    /// busy, and nearly all of a build's time is reading the table from disk.
    /// So it first reads the table `rowsPerStep` rows at a time, letting
    /// appends and reads in between, which leaves the pages in the system's
    /// file cache for the one statement that can't be split. Snapshots give
    /// the same answers meanwhile, as slowly as before.
    ///
    /// SQLite commits each index whole. A crowd killed part-way leaves the
    /// ones it finished, and the next launch builds the rest.
    @discardableResult
    public func buildQueryIndexes(rowsPerStep: Int = 200) async throws -> [String] {
        var built: [String] = []
        for index in AgentEventStoreSchema.queryIndexes {
            guard try withDB({ try !AgentEventStoreSchema.hasIndex($0, index.name) }) else { continue }
            var last: Int64? = 0
            while let after = last {
                last = try withDB { db in
                    try db.first("""
                        SELECT MAX(rowid) FROM
                          (SELECT rowid FROM \(index.table) NOT INDEXED WHERE rowid > ? ORDER BY rowid LIMIT ?)
                        """, [.int(after), .int(rowsPerStep)]) { $0.optionalInt(0) } ?? nil
                }
                await Task.yield()
                try Task.checkCancellation()
            }
            try withDB { try $0.run(index.create) }
            built.append(index.name)
            await Task.yield()
        }
        return built
    }

    private func buildMissingQueryIndexes() async {
        let start = ContinuousClock.now
        do {
            let built = try await buildQueryIndexes()
            guard !built.isEmpty else { return }
            CrowLog.info("[AgentEventStore] built \(built.joined(separator: ", ")) in \(ContinuousClock.now - start)")
        } catch is CancellationError {
            // crowd is exiting: the next launch builds them.
        } catch {
            CrowLog.info("[AgentEventStore] couldn't build the query indexes, so long sessions open slowly: \(error)")
        }
    }

    // MARK: - Projection rows

    /// Loads what `AgentProjection.apply` needs for `events`: the status row
    /// and counters, every row the events name, every pending request, every
    /// live task, and the open items of the active turn and of every turn the
    /// events name.
    private func loadState(
        _ db: SQLiteConnection, session: UUID, events: [AgentRuntimeEvent],
        statusRow: StatusRow?, highWater: Int64
    ) throws -> AgentProjectionState {
        var state = AgentProjectionState(
            sessionID: session, status: statusRow?.status, latestTurnID: statusRow?.latestTurnID,
            itemCount: statusRow?.itemCount ?? 0, turnCount: statusRow?.turnCount ?? 0, highWater: highWater)
        let rows = AgentProjection.rowsToLoad(
            for: events, status: statusRow?.status, latestTurnID: statusRow?.latestTurnID)
        let key = session.uuidString
        for itemID in rows.itemIDs {
            if let item = try db.first(
                "SELECT \(Self.itemColumns) FROM agent_items WHERE session_id = ? AND item_id = ?",
                [.text(key), .text(itemID)], decodeItem) {
                state.items[itemID] = item
            }
        }
        for turnID in rows.turnIDs {
            if let turn = try readTurn(db, session, turnID) { state.turns[turnID] = turn }
            try db.query("""
                SELECT \(Self.itemColumns) FROM agent_items
                WHERE session_id = ? AND turn_id = ? AND status IN ('pending', 'running', 'waiting')
                """, [.text(key), .text(turnID)]) { row in
                let item = try decodeItem(row)
                state.items[item.item.itemID] = item
            }
        }
        for requestID in rows.requestIDs {
            if let request = try db.first("""
                SELECT payload_json, created_session_seq, updated_session_seq
                FROM agent_runtime_requests WHERE session_id = ? AND request_id = ?
                """, [.text(key), .text(requestID)], { try decodeRequest($0, from: 0) }) {
                state.requests[requestID] = request
            }
        }
        for request in try readPendingRequests(db, session) {
            state.requests[request.request.requestID] = request
        }
        for taskID in rows.taskIDs {
            if let task = try db.first("""
                SELECT payload_json, created_session_seq, updated_session_seq
                FROM agent_tasks WHERE session_id = ? AND task_id = ?
                """, [.text(key), .text(taskID)], decodeTask) {
                state.tasks[taskID] = task
            }
        }
        for task in try readTasks(db, session, liveOnly: true) {
            state.tasks[task.task.taskID] = task
        }
        // A live task's launching call ends with it when the runner's
        // session.ended comes, in whatever batch that is.
        for itemID in Set(state.tasks.values.filter { $0.task.status.isLive }.compactMap(\.task.itemID))
        where state.items[itemID] == nil {
            if let item = try db.first(
                "SELECT \(Self.itemColumns) FROM agent_items WHERE session_id = ? AND item_id = ?",
                [.text(key), .text(itemID)], decodeItem) {
                state.items[itemID] = item
            }
        }
        return state
    }

    private func writeProjections(_ db: SQLiteConnection, state: AgentProjectionState, storedAt: Date) throws {
        let key = state.sessionID.uuidString
        for itemID in state.changes.itemIDs.sorted() {
            guard let row = state.items[itemID] else { continue }
            let item = row.item
            try db.run("""
                INSERT INTO agent_items
                    (session_id, item_id, turn_id, thread_id, parent_item_id, kind, status, ordinal,
                     created_session_seq, updated_session_seq, payload_json)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(session_id, item_id) DO UPDATE SET
                    turn_id = excluded.turn_id, thread_id = excluded.thread_id,
                    parent_item_id = excluded.parent_item_id, kind = excluded.kind,
                    status = excluded.status, updated_session_seq = excluded.updated_session_seq,
                    payload_json = excluded.payload_json
                """, [
                    .text(key), .text(item.itemID), .text(item.turnID), .text(row.threadID),
                    .text(item.parentItemID), .text(item.kind.rawValue), .text(item.status.rawValue),
                    .int(row.ordinal), .int(row.createdSessionSeq), .int(row.updatedSessionSeq),
                    .text(try encode(item)),
                ])
        }
        for turnID in state.changes.turnIDs.sorted() {
            guard let turn = state.turns[turnID] else { continue }
            try db.run("""
                INSERT INTO agent_turns
                    (session_id, turn_id, status, ordinal, started_at, ended_at, failure_class,
                     total_input_tokens, output_tokens, cost_usd, created_session_seq,
                     updated_session_seq, payload_json)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(session_id, turn_id) DO UPDATE SET
                    status = excluded.status, started_at = excluded.started_at,
                    ended_at = excluded.ended_at, failure_class = excluded.failure_class,
                    total_input_tokens = excluded.total_input_tokens,
                    output_tokens = excluded.output_tokens, cost_usd = excluded.cost_usd,
                    updated_session_seq = excluded.updated_session_seq,
                    payload_json = excluded.payload_json
                """, [
                    .text(key), .text(turn.turnID), .text(turn.status.rawValue), .int(turn.ordinal),
                    .text(turn.startedAt), .text(turn.endedAt), .text(turn.failure?.failureClass.rawValue),
                    .int(turn.usage?.totalInputTokens), .int(turn.usage?.outputTokens),
                    .double(turn.costUSD), .int(turn.createdSessionSeq), .int(turn.updatedSessionSeq),
                    .text(try encode(turn)),
                ])
        }
        for requestID in state.changes.requestIDs.sorted() {
            guard let row = state.requests[requestID] else { continue }
            let request = row.request
            try db.run("""
                INSERT INTO agent_runtime_requests
                    (session_id, request_id, turn_id, item_id, kind, status, response_capability,
                     created_at, resolved_at, created_session_seq, updated_session_seq, payload_json)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(session_id, request_id) DO UPDATE SET
                    turn_id = excluded.turn_id, item_id = excluded.item_id, kind = excluded.kind,
                    status = excluded.status, response_capability = excluded.response_capability,
                    created_at = excluded.created_at, resolved_at = excluded.resolved_at,
                    updated_session_seq = excluded.updated_session_seq,
                    payload_json = excluded.payload_json
                """, [
                    .text(key), .text(request.requestID), .text(request.turnID), .text(request.itemID),
                    .text(request.kind.rawValue), .text(request.status.rawValue),
                    .text(request.responseCapability.type.rawValue), .text(request.createdAt),
                    .text(request.resolvedAt), .int(row.createdSessionSeq), .int(row.updatedSessionSeq),
                    .text(try encode(request)),
                ])
        }
        for taskID in state.changes.taskIDs.sorted() {
            guard let row = state.tasks[taskID] else { continue }
            let task = row.task
            try db.run("""
                INSERT INTO agent_tasks
                    (session_id, task_id, kind, status, item_id, started_at, ended_at,
                     created_session_seq, updated_session_seq, payload_json)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(session_id, task_id) DO UPDATE SET
                    kind = excluded.kind, status = excluded.status, item_id = excluded.item_id,
                    started_at = excluded.started_at, ended_at = excluded.ended_at,
                    updated_session_seq = excluded.updated_session_seq,
                    payload_json = excluded.payload_json
                """, [
                    .text(key), .text(task.taskID), .text(task.kind.rawValue), .text(task.status.rawValue),
                    .text(task.itemID), .text(task.startedAt), .text(task.endedAt),
                    .int(row.createdSessionSeq), .int(row.updatedSessionSeq), .text(try encode(task)),
                ])
        }
        try db.run("""
            INSERT INTO agent_session_status
                (session_id, run_status, active_turn_id, latest_turn_id, item_count, turn_count,
                 updated_session_seq, payload_json)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(session_id) DO UPDATE SET
                run_status = excluded.run_status, active_turn_id = excluded.active_turn_id,
                latest_turn_id = excluded.latest_turn_id, item_count = excluded.item_count,
                turn_count = excluded.turn_count, updated_session_seq = excluded.updated_session_seq,
                payload_json = excluded.payload_json
            """, [
                .text(key), .text(state.status.runStatus?.rawValue), .text(state.status.activeTurnID),
                .text(state.latestTurnID), .int(state.itemCount), .int(state.turnCount),
                .int(state.highWater), .text(try encode(state.status)),
            ])
    }

    // MARK: - Row readers

    private struct StatusRow {
        var status: AgentSessionStatus
        var latestTurnID: String?
        var itemCount: Int64
        var turnCount: Int64
    }

    private static let itemColumns =
        "thread_id, ordinal, created_session_seq, updated_session_seq, item_id, payload_json"

    private func decodeItem(_ row: SQLiteRow) throws -> AgentItemProjection {
        AgentItemProjection(
            item: try decode(AgentRuntimeItem.self, row.text(5)),
            threadID: row.text(0), ordinal: row.int(1),
            createdSessionSeq: row.int(2), updatedSessionSeq: row.int(3))
    }

    private func decodeRequest(_ row: SQLiteRow, from column: Int32) throws -> AgentRequestProjection {
        AgentRequestProjection(
            request: try decode(AgentRuntimeRequest.self, row.text(column)),
            createdSessionSeq: row.int(column + 1), updatedSessionSeq: row.int(column + 2))
    }

    private func decodeTask(_ row: SQLiteRow) throws -> AgentTaskProjection {
        AgentTaskProjection(
            task: try decode(AgentRuntimeTask.self, row.text(0)),
            createdSessionSeq: row.int(1), updatedSessionSeq: row.int(2))
    }

    /// The session's tasks, oldest first; only the running ones with `liveOnly`.
    private func readTasks(_ db: SQLiteConnection, _ session: UUID, liveOnly: Bool) throws -> [AgentTaskProjection] {
        var tasks: [AgentTaskProjection] = []
        let sql = "SELECT payload_json, created_session_seq, updated_session_seq FROM agent_tasks WHERE session_id = ?"
            + (liveOnly ? " AND status = '\(AgentTaskStatus.running.rawValue)'" : "")
        try db.query(sql, [.text(session.uuidString)]) { row in
            tasks.append(try decodeTask(row))
        }
        return AgentProjection.ordered(tasks)
    }

    /// The tasks a snapshot page needs (crow#1698): the live ones, and the
    /// ended ones its items launched or its turns woke for. Each is its own
    /// query, on its own index: as one `OR`, SQLite reads every task of the
    /// session.
    private func readPageTasks(
        _ db: SQLiteConnection, _ session: UUID, launchedBy itemIDs: Set<String>, wokeFor taskIDs: Set<String>
    ) throws -> [AgentTaskProjection] {
        var tasks = try readTasks(db, session, liveOnly: true)
        var seen = Set(tasks.map(\.task.taskID))
        for (column, ids) in [("item_id", itemIDs), ("task_id", taskIDs)] where !ids.isEmpty {
            try db.query("""
                SELECT payload_json, created_session_seq, updated_session_seq FROM agent_tasks
                WHERE session_id = ? AND \(AgentEventStoreSchema.isEndedTask)
                  AND \(column) IN (\(Array(repeating: "?", count: ids.count).joined(separator: ", ")))
                """, [.text(session.uuidString)] + ids.sorted().map { .text($0) }) { row in
                let task = try decodeTask(row)
                // One both launched from the page and woken for in it.
                if seen.insert(task.task.taskID).inserted { tasks.append(task) }
            }
        }
        return AgentProjection.ordered(tasks)
    }

    /// The main conversation's items before `ordinal` that are still at
    /// work, oldest first: the active turn's open items, and the calls that
    /// launched a live task (one sent to the background has completed, and
    /// its turn may have ended). The task list isn't one: it has its own
    /// field. The unary `+` keeps SQLite off the
    /// thread's index, which would read every older item of the session:
    /// the turn's and the item's own indexes read only what is wanted.
    private func readOpenItems(
        _ db: SQLiteConnection, _ session: UUID, activeTurn: String?, before ordinal: Int64, except: Set<String>
    ) throws -> [AgentItemProjection] {
        let key = session.uuidString
        var found: [AgentItemProjection] = []
        if let activeTurn {
            try db.query("""
                SELECT \(Self.itemColumns) FROM agent_items
                WHERE session_id = ? AND turn_id = ? AND status IN ('pending', 'running', 'waiting')
                  AND kind != '\(AgentItemKind.todoList.rawValue)' AND +thread_id = ? AND +ordinal < ?
                """, [.text(key), .text(activeTurn), .text(AgentProjection.mainThreadID), .int(ordinal)]) { row in
                found.append(try decodeItem(row))
            }
        }
        try db.query("""
            SELECT \(Self.itemColumns) FROM agent_items
            WHERE session_id = ? AND +thread_id = ? AND +ordinal < ? AND item_id IN
              (SELECT item_id FROM agent_tasks WHERE session_id = ? AND status = '\(AgentTaskStatus.running.rawValue)')
            """, [.text(key), .text(AgentProjection.mainThreadID), .int(ordinal), .text(key)]) { row in
            found.append(try decodeItem(row))
        }
        var seen = except
        return found.filter { seen.insert($0.item.itemID).inserted }.sorted { $0.ordinal < $1.ordinal }
    }

    /// How far up a request's call the chain is read: a subagent's
    /// subagent's call is two calls below the main conversation.
    static let requestChainDepth = 16

    /// How many files of one change a request carries (crow#1873).
    static let requestFileLimit = 256

    /// How far past `requestFileLimit` a change's files are counted.
    static let requestFileCountLimit = 65_536

    /// Each request's tool call and the calls above it (crow#1732), each
    /// once, oldest first, with the change's other files when the call is the
    /// first file of a change split into one call per file (crow#1873,
    /// `AgentRuntimeID.file`): the request covers them all. Those in `held`
    /// (the page) come from it. A change with more files than
    /// `requestFileLimit` has the rest counted, not read: its count is by its
    /// first call's id.
    private func readRequestChains(
        _ db: SQLiteConnection, _ session: UUID, _ requests: [AgentRuntimeRequest], held: [AgentItemProjection]
    ) throws -> (items: [AgentItemProjection], fileCounts: [String: Int]) {
        var known = Dictionary(held.map { ($0.item.itemID, $0) }, uniquingKeysWith: { first, _ in first })
        var chains: [String: AgentItemProjection] = [:]
        var fileCounts: [String: Int] = [:]
        func exists(_ id: String) throws -> Bool {
            try db.first(
                "SELECT 1 FROM agent_items WHERE session_id = ? AND item_id = ?",
                [.text(session.uuidString), .text(id)]) { _ in true } ?? false
        }
        func read(_ id: String) throws -> AgentItemProjection? {
            if let page = known[id] { return page }
            let item = try db.first(
                "SELECT \(Self.itemColumns) FROM agent_items WHERE session_id = ? AND item_id = ?",
                [.text(session.uuidString), .text(id)]) { try decodeItem($0) }
            if let item { known[id] = item }
            return item
        }
        for request in requests {
            if let id = request.itemID, let first = try read(id), Self.isFileChangeCall(first) {
                var index = 1
                while index < Self.requestFileLimit {
                    let fileID = AgentRuntimeID.file(id, index: index)
                    guard let file = try read(fileID), Self.isFileChangeCall(file),
                          file.item.turnID == first.item.turnID else { break }
                    chains[fileID] = file
                    index += 1
                }
                if index == Self.requestFileLimit {
                    while index < Self.requestFileCountLimit, try exists(AgentRuntimeID.file(id, index: index)) {
                        index += 1
                    }
                    if index > Self.requestFileLimit { fileCounts[id] = index }
                }
            }
            var next = request.itemID
            var depth = 0
            while let id = next, depth < Self.requestChainDepth, chains[id] == nil {
                depth += 1
                guard let item = try read(id) else { break }
                chains[id] = item
                next = item.item.parentItemID
            }
        }
        return (chains.values.sorted { $0.ordinal < $1.ordinal }, fileCounts)
    }

    private static func isFileChangeCall(_ row: AgentItemProjection) -> Bool {
        row.item.kind == .toolCall && row.item.toolKind == .fileChange
    }

    private func readTurn(_ db: SQLiteConnection, _ session: UUID, _ turnID: String) throws -> AgentTurnProjection? {
        try db.first(
            "SELECT payload_json FROM agent_turns WHERE session_id = ? AND turn_id = ?",
            [.text(session.uuidString), .text(turnID)]) { try decode(AgentTurnProjection.self, $0.text(0)) }
    }

    /// The input and output tokens every turn of the session used
    /// (crow#1873), from the columns `turn.completed`'s usage fills.
    private func readTotalTokens(_ db: SQLiteConnection, _ session: UUID) throws -> Int64 {
        try db.first("""
            SELECT COALESCE(SUM(COALESCE(total_input_tokens, 0) + COALESCE(output_tokens, 0)), 0)
            FROM agent_turns WHERE session_id = ? AND \(AgentEventStoreSchema.hasTokens)
            """, [.text(session.uuidString)]) { $0.int(0) } ?? 0
    }

    private func readStatus(_ db: SQLiteConnection, _ session: UUID) throws -> StatusRow? {
        try db.first("""
            SELECT payload_json, latest_turn_id, item_count, turn_count
            FROM agent_session_status WHERE session_id = ?
            """, [.text(session.uuidString)]) { row in
            StatusRow(
                status: try decode(AgentSessionStatus.self, row.text(0)),
                latestTurnID: row.optionalText(1), itemCount: row.int(2), turnCount: row.int(3))
        }
    }

    private func readStatusRows(_ db: SQLiteConnection) throws -> [AgentStoredStatusRow] {
        var rows: [AgentStoredStatusRow] = []
        try db.query("""
            SELECT s.payload_json, COALESCE(m.high_water, 0), COALESCE(m.pruned_through, 0)
            FROM agent_session_status s LEFT JOIN agent_streams m ON m.session_id = s.session_id
            ORDER BY s.session_id
            """) { row in
            rows.append(AgentStoredStatusRow(
                status: try decode(AgentSessionStatus.self, row.text(0)),
                highWater: row.int(1), prunedThrough: row.int(2)))
        }
        return rows
    }

    private func readPendingRequests(_ db: SQLiteConnection, _ session: UUID) throws -> [AgentRequestProjection] {
        var requests: [AgentRequestProjection] = []
        try db.query("""
            SELECT payload_json, created_session_seq, updated_session_seq
            FROM agent_runtime_requests WHERE session_id = ? AND status = 'pending'
            """, [.text(session.uuidString)]) { row in
            requests.append(try decodeRequest(row, from: 0))
        }
        return AgentProjection.orderedPending(requests)
    }

    private func readStream(_ db: SQLiteConnection, _ session: UUID) throws -> (highWater: Int64, prunedThrough: Int64) {
        try db.first(
            "SELECT high_water, pruned_through FROM agent_streams WHERE session_id = ?",
            [.text(session.uuidString)]) { ($0.int(0), $0.int(1)) } ?? (0, 0)
    }

    private func readReceipt(_ db: SQLiteConnection, _ commandID: String) throws -> AgentCommandReceipt? {
        try db.first("""
            SELECT session_id, command_type, accepted_at, result_session_seq, status, error
            FROM agent_command_receipts WHERE command_id = ?
            """, [.text(commandID)]) { row in
            guard let session = UUID(uuidString: row.text(0)),
                  let status = AgentCommandReceiptStatus(rawValue: row.text(4)) else {
                throw AgentEventStoreError.corruptRow("receipt \(commandID)")
            }
            return AgentCommandReceipt(
                commandID: commandID, sessionID: session, commandType: row.text(1),
                acceptedAt: Date(timeIntervalSince1970: row.double(2)),
                resultSessionSeq: row.optionalInt(3), status: status, error: row.optionalText(5))
        }
    }

    private func isStored(_ db: SQLiteConnection, _ eventID: String) throws -> Bool {
        try db.first("SELECT 1 FROM agent_events WHERE event_id = ?", [.text(eventID)]) { _ in true } ?? false
    }

    private func knownSessions(_ db: SQLiteConnection) throws -> [UUID] {
        var sessions: Set<UUID> = []
        try db.query("""
            SELECT session_id FROM agent_streams
            UNION SELECT session_id FROM agent_session_status
            UNION SELECT session_id FROM agent_command_receipts
            UNION SELECT session_id FROM agent_runner_cursors
            """) { row in
            if let id = UUID(uuidString: row.text(0)) { sessions.insert(id) }
        }
        return sessions.sorted { $0.uuidString < $1.uuidString }
    }

    /// Every table with a `session_id` column, in the order `deleteStep`
    /// empties them. Constants of the build, never outside input. First those
    /// with a row per thing that happened, each with the column to delete by: an
    /// index holds it after `session_id`, so finding the next rows is a seek.
    private static let sessionRowTables = [
        (table: "agent_events", order: "session_seq"), (table: "agent_items", order: "ordinal"),
        (table: "agent_turns", order: "ordinal"), (table: "agent_tasks", order: "task_id"),
        (table: "agent_runtime_requests", order: "request_id"),
        (table: "agent_command_receipts", order: "rowid"),
    ]
    /// Then those that hold where the session is, and that `knownSessions`
    /// finds it by.
    private static let sessionMarkTables = ["agent_session_status", "agent_runner_cursors", "agent_streams"]

    /// Test support: a raw query on the store's own connection, every value
    /// as text (NULL as an empty string).
    func rawRowsForTests(_ sql: String) throws -> [[String]] {
        try withDB { db in
            var rows: [[String]] = []
            try db.query(sql) { row in
                rows.append((0..<row.columnCount).map { row.text($0) })
            }
            return rows
        }
    }

    /// Test support: the SQL of every statement run so far, for its plan.
    func preparedSQLForTests() throws -> [String] {
        try withDB { $0.preparedSQL.sorted() }
    }

    // MARK: - Coding

    private func withDB<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        guard let db else { throw AgentEventStoreError.closed }
        do {
            return try body(db)
        } catch let error as SQLiteError {
            throw AgentEventStoreError.sqlite(error)
        }
    }

    private func encode<T: Encodable>(_ value: T) throws -> String {
        do {
            return String(decoding: try encoder.encode(value), as: UTF8.self)
        } catch {
            throw AgentEventStoreError.corruptRow("cannot encode \(T.self): \(error)")
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        do {
            return try decoder.decode(type, from: Data(json.utf8))
        } catch {
            throw AgentEventStoreError.corruptRow("cannot decode \(T.self): \(error)")
        }
    }

    /// The event's `payload`, as JSON.
    private func encodePayload(_ body: AgentRuntimeEventBody) throws -> String {
        switch body {
        case .sessionStarted(let payload): try encode(payload)
        case .sessionEnded(let payload): try encode(payload)
        case .turnStarted(let payload): try encode(payload)
        case .turnCompleted(let payload): try encode(payload)
        case .itemUpserted(let payload): try encode(payload)
        case .itemDelta(let payload): try encode(payload)
        case .requestOpened(let payload): try encode(payload)
        case .requestResolved(let payload): try encode(payload)
        case .usageUpdated(let payload): try encode(payload)
        case .notice(let payload): try encode(payload)
        case .taskUpdated(let payload): try encode(payload)
        case .suggestionUpdated(let payload): try encode(payload)
        case .unknown(_, let raw): try encode(raw)
        }
    }

    /// Rebuilds a stored event from its row (`seq, session_seq, runner_seq,
    /// type, v, occurred_at, payload_json`) through the contract's own decoder.
    private func decodeEvent(_ row: SQLiteRow, session: UUID) throws -> AgentRuntimeEvent {
        var json = "{\"v\":\(row.int(4)),\"session_id\":\"\(session.uuidString)\""
        json += ",\"seq\":\(row.int(0)),\"session_seq\":\(row.int(1))"
        if let runnerSeq = row.optionalInt(2) { json += ",\"runner_seq\":\(runnerSeq)" }
        json += ",\"at\":\(try encode(row.text(5))),\"type\":\(try encode(row.text(3)))"
        json += ",\"payload\":\(row.text(6))}"
        return try decode(AgentRuntimeEvent.self, json)
    }

    /// The turn and item an event is about, for the log's indexed columns.
    private static func refs(of body: AgentRuntimeEventBody) -> (turnID: String?, itemID: String?) {
        switch body {
        case .turnStarted(let p): (p.turnID, p.userItemID)
        case .turnCompleted(let p): (p.turnID, nil)
        case .itemUpserted(let p): (p.turnID, p.itemID)
        case .itemDelta(let p): (p.turnID, p.itemID)
        case .requestOpened(let p), .requestResolved(let p): (p.turnID, p.itemID)
        case .usageUpdated(let p): (p.turnID, nil)
        case .notice(let p): (p.turnID, nil)
        case .taskUpdated(let p): (nil, p.itemID)
        case .suggestionUpdated(let p): (p.turnID, nil)
        case .sessionStarted, .sessionEnded, .unknown: (nil, nil)
        }
    }
}
