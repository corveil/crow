import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

/// An SDK session's events, for any transport (crow#1620).
///
/// - `get-agent-events` — read. Events after `after_session_seq` (default 0),
///   up to `limit` (default 100, at most 1,000) and about 1 MiB, with
///   `high_water` and `pruned_through`. A cursor older than `pruned_through`
///   gets `snapshot_required: true` and no events. `crow agent-events`.
/// - `get-agent-snapshot` — read. The status row, the open requests and one
///   thread's newest items before `before_ordinal` (up to `limit`, default
///   200), with `has_more_before` and the `before_ordinal` to page from next.
///   `max_bytes` makes the page smaller: about that much of items, and at
///   least one. A slow link shows a small page sooner.
///   `thread_id` is `main` (the default) or a subagent's thread, named by
///   the item id of its task tool call; the answer names the thread it paged
///   (crow#1732). The status row carries the session's `harness` and
///   `capabilities` from its latest `session.started` (crow#1868), so a
///   reader gates its controls without that event.
/// - `agent-events-subscribe` / `agent-events-unsubscribe` — the browser's
///   live stream. Handled by `RPCWebSocketHandler` before the dispatcher,
///   because they bind to the calling connection; over the Unix socket and
///   `POST /rpc`, which can't push, they answer with an error naming
///   `get-agent-events`.
///
/// Both reads refuse a session that never ran on the SDK runtime. Always
/// registered so the parity ledger doesn't depend on wiring. crowd always
/// passes its store (crow#1677); without one they answer with an application
/// error.
func makeAgentEventsHandlers(
    store: AgentEventStore?,
    appState: AppState
) -> [String: CommandRouter.Handler] {
    [
        "get-agent-events": { params in
            try await mapRPCError {
                let (store, session) = try await AgentEventsRPC.open(params, store: store, appState: appState)
                let after = try AgentEventsRPC.int(params, "after_session_seq", default: 0, range: 0...Int.max)
                let limit = try AgentEventsRPC.int(params, "limit", default: 100, range: 1...1_000)
                let page = try await store.events(session: session, after: Int64(after), limit: limit)
                return AgentEventsRPC.pageJSON(session: session, page: page)
            }
        },
        "get-agent-snapshot": { params in
            try await mapRPCError {
                let (store, session) = try await AgentEventsRPC.open(params, store: store, appState: appState)
                let limit = try AgentEventsRPC.int(params, "limit", default: 200, range: 1...1_000)
                let thread = try AgentEventsRPC.thread(params)
                let maxBytes = try AgentEventsRPC.maxBytes(params) ?? AgentEventsRPC.frameBytes
                var before: Int64?
                if let raw = params["before_ordinal"], raw != .null {
                    guard let value = raw.intValue, value > 0 else {
                        throw DaemonRPCError.invalidParams("before_ordinal must be an item ordinal (1 or more)")
                    }
                    before = Int64(value)
                }
                let snapshot = try await store.snapshot(
                    session: session, thread: thread, itemLimit: limit, beforeOrdinal: before,
                    maxBytes: min(maxBytes, AgentEventsRPC.frameBytes))
                var result = AgentEventsRPC.fit(snapshot, frameBytes: AgentEventsRPC.frameBytes, keepOne: true)
                result["session_id"] = .string(session.uuidString)
                result["high_water"] = .int(Int(snapshot.snapshotSessionSeq))
                return result
            }
        },
        "agent-events-subscribe": { _ in
            throw DaemonRPCError.applicationError(AgentEventHub.needsWebSocket(AgentEventHub.subscribeMethod))
        },
        "agent-events-unsubscribe": { _ in
            throw DaemonRPCError.applicationError(AgentEventHub.needsWebSocket(AgentEventHub.unsubscribeMethod))
        },
    ]
}

enum AgentEventsRPC {
    static let storeClosed = "This crowd has no agent event store, so it can't show SDK sessions."

    /// The WebSocket frame ceiling a snapshot is fitted to.
    static let frameBytes = CrowDaemon.maxWebSocketFrameSize

    /// The store and the session, once the session may be read.
    static func open(
        _ params: [String: JSONValue], store: AgentEventStore?, appState: AppState
    ) async throws -> (AgentEventStore, UUID) {
        guard let raw = params["session_id"]?.stringValue, let session = UUID(uuidString: raw) else {
            throw DaemonRPCError.invalidParams("session_id must be a session UUID")
        }
        guard let store else { throw DaemonRPCError.applicationError(storeClosed) }
        try await authorize(session, store: store, appState: appState)
        return (store, session)
    }

    /// Throws unless `session` runs on the SDK runtime, or did: a session
    /// that fell back to the terminal keeps its events.
    static func authorize(_ session: UUID, store: AgentEventStore, appState: AppState) async throws {
        let found = await MainActor.run { appState.sessions.first { $0.id == session }.map { ($0.name, $0.agentRuntime) } }
        guard let (name, runtime) = found else {
            throw DaemonRPCError.invalidParams("No session \(session.uuidString).")
        }
        if runtime == .sdk { return }
        if try await store.streamMarks(session: session).highWater > 0 { return }
        throw DaemonRPCError.applicationError(
            "Session \(name) has never run on the SDK runtime, so it has no agent events.")
    }

    /// `thread_id`: `main` when absent, else a subagent's thread, the item id
    /// of the task tool call that launched it.
    static func thread(_ params: [String: JSONValue]) throws -> String {
        guard let raw = params["thread_id"], raw != .null else { return AgentProjection.mainThreadID }
        guard let thread = raw.stringValue, !thread.isEmpty, thread.utf8.count <= 1_024 else {
            throw DaemonRPCError.invalidParams(
                "thread_id must be \"\(AgentProjection.mainThreadID)\" or the item id of a subagent's task tool call")
        }
        return thread
    }

    /// `max_bytes`: how much of items a snapshot's page may hold. Nil when
    /// absent; one past the frame ceiling means the ceiling.
    static func maxBytes(_ params: [String: JSONValue]) throws -> Int? {
        guard let raw = params["max_bytes"], raw != .null else { return nil }
        return try int(params, "max_bytes", default: 0, range: 1...Int.max)
    }

    static func int(_ params: [String: JSONValue], _ key: String, default value: Int, range: ClosedRange<Int>) throws -> Int {
        guard let raw = params[key], raw != .null else { return value }
        guard let int = raw.intValue, range.contains(int) else {
            throw DaemonRPCError.invalidParams(
                "\(key) must be a whole number" + (range.upperBound == Int.max
                    ? " of \(range.lowerBound) or more" : " from \(range.lowerBound) to \(range.upperBound)"))
        }
        return int
    }

    /// A page of events as `get-agent-events` and a replay carry it.
    static func pageJSON(session: UUID, page: AgentEventPage) -> [String: JSONValue] {
        [
            "session_id": .string(session.uuidString),
            "events": .array(page.events.map(json)),
            "high_water": .int(Int(page.highWater)),
            "pruned_through": .int(Int(page.prunedThrough)),
            "snapshot_required": .bool(page.snapshotRequired),
            "has_more": .bool(page.hasMore),
        ]
    }

    /// A snapshot as JSON, its oldest items dropped until it encodes within
    /// `frameBytes` (`has_more_before` then says older items exist).
    /// `status` is the status row, with the `harness` and `capabilities` of
    /// the latest `session.started` (crow#1868): a browser that joins after
    /// that event, even once it is pruned, gates its controls by them.
    /// `thread_id` names the thread the page is of (crow#1732). With
    /// `keepOne` the newest item stays even when it alone is larger, so a
    /// page always moves on. `before_ordinal` is where the next older page
    /// starts. `task_list` is the current task list, whether or not its item
    /// is in the page, so a reload rebuilds the Tasks panel (crow#1628).
    /// `tasks` are the live tasks and the ended ones the page needs, as
    /// `task.updated` carries them (crow#1698): the view links a running task
    /// to the call that launched it, and labels a turn a task's end woke.
    /// An ended task leaves out its `summary` and `usage`: its call's output
    /// already holds the summary, and a page of them would crowd out items.
    /// An ended task whose item or turn is dropped to fit goes with it.
    /// `request_items` are each open request's tool call and the calls
    /// above it that the page doesn't hold (crow#1732): a subagent's call is
    /// never in the main thread's page, and the view reads the call's input
    /// and its subagent from them. Room for them is kept whether or not the
    /// page holds them, up to a quarter of the frame: a request's own call
    /// first, then the other files of a change split into one call per file
    /// (crow#1873), then the calls above it. `request_items_left_out` names
    /// the ones that didn't fit and the page doesn't hold either, so a reader
    /// says a change's file list is incomplete instead of drawing fewer
    /// files as if they were all. `request_file_counts` gives how many files
    /// a change has, by its first call's id, when it has more than crowd
    /// reads for a request (`AgentEventStore.requestFileLimit`): the rest
    /// are counted, never carried or named. `usage_total` is `{tokens}`,
    /// what every turn of the session used (crow#1873), on the newest page
    /// only: the SDK view's header shows the session's tokens whatever page
    /// is loaded. `open_items` are the main thread's items still at work that
    /// are older than the page (`AgentSessionSnapshot.openItems`), the newest
    /// first up to `openBytes`: a small first page doesn't lose a running call.
    /// They count from the page as cut here, so one the cut drops moves there.
    /// `open_items_left_out` names the ones that had no room: still at work,
    /// so a reader that holds one keeps it.
    static func fit(
        _ snapshot: AgentSessionSnapshot, frameBytes: Int, keepOne: Bool, openBytes: Int = 0
    ) -> [String: JSONValue] {
        let items = snapshot.items.map(json)
        let sizes = items.map { encodedSize($0) + 1 }
        let taskJSON = { (task: AgentRuntimeTask) -> JSONValue in
            guard !task.status.isLive else { return json(task) }
            var ended = task
            ended.summary = nil
            ended.usage = nil
            return json(ended)
        }
        var shape: [String: JSONValue] = [
            "status": snapshot.status.map(json) ?? .null,
            "open_requests": .array(snapshot.openRequests.map(json)),
            "items": .array([]),
            "turns": .array(snapshot.turns.map(json)),
            "has_more_before": .bool(snapshot.hasMoreBefore),
            "before_ordinal": .null,
            "snapshot_session_seq": .int(Int(snapshot.snapshotSessionSeq)),
            "pruned_through": .int(Int(snapshot.prunedThrough)),
            "task_list": .null,
            "tasks": .array(snapshot.tasks.map(taskJSON)),
            "thread_id": snapshot.threadID.map { .string($0) } ?? .null,
            "request_items": .array([]),
            "request_items_left_out": .array([]),
            "open_items": .array([]),
            "open_items_left_out": .array([]),
            "request_file_counts": .object(snapshot.requestFileCounts.mapValues { .int($0) }),
            "usage_total": snapshot.totalTokens.map { .object(["tokens": .int(Int($0))]) } ?? .null,
        ]
        // Counted in the envelope below, unless it alone would crowd out the
        // items.
        if let list = snapshot.taskList.map(json), encodedSize(list) <= frameBytes / 4 {
            shape["task_list"] = list
        }
        // A request's own call, then its change's other files, then the calls
        // above it, the newest first within each: a request's own call
        // outranks its subagent's.
        let own = Set(snapshot.openRequests.compactMap(\.itemID))
        let rank = { (item: AgentItemProjection) -> Int in
            let id = item.item.itemID
            if own.contains(id) { return 0 }
            return own.contains { AgentRuntimeID.isOtherFile(id, of: $0) } ? 1 : 2
        }
        let newestFirst = Array(snapshot.requestItems.reversed())
        let ranked = (0...2).flatMap { r in newestFirst.filter { rank($0) == r } }
        var chosen = Set<String>()
        var carriedBytes = 0
        for item in ranked {
            let size = encodedSize(json(item)) + 1
            guard carriedBytes + size <= frameBytes / 4 else { continue }
            carriedBytes += size
            chosen.insert(item.item.itemID)
        }
        let carried = snapshot.requestItems.filter { chosen.contains($0.item.itemID) }
        // Named, at most, are the ones not carried: counted before the page is cut.
        let notCarried = snapshot.requestItems.map(\.item.itemID).filter { !chosen.contains($0) }
        let leftOutBytes = encodedSize(.array(notCarried.map { .string($0) }))
        // The envelope around the snapshot: the response and subscribe fields.
        let overhead = encodedSize(.object(shape)) + carriedBytes + leftOutBytes + 512
        // What is still at work above the page, in room of its own: the
        // store's, then the page's own items as the cut below drops them.
        let liveCalls = Set(snapshot.tasks.filter(\.status.isLive).compactMap(\.itemID))
        var working = openBytes > 0 ? snapshot.openItems.map { (item: $0, size: encodedSize(json($0)) + 1) } : []
        let isWorking = { (item: AgentRuntimeItem) -> Bool in
            guard openBytes > 0, !chosen.contains(item.itemID) else { return false }
            if liveCalls.contains(item.itemID) { return true }
            return item.turnID == snapshot.status?.activeTurnID && item.kind != .todoList && AgentProjection.isOpen(item.status)
        }
        var first = 0
        var pageBytes = sizes.reduce(0, +)
        var open: [AgentItemProjection] = []
        var openLeftOut: [String] = []
        // Each round chooses the newest of them that fit, then cuts the page
        // to what is left. A cut that drops another starts the next round.
        while true {
            open = []
            openLeftOut = []
            var openTotal = 0
            for (item, size) in working.reversed() {
                if openTotal + size <= openBytes {
                    openTotal += size
                    open.append(item)
                } else {
                    openLeftOut.append(item.item.itemID)
                }
            }
            open.reverse()
            openLeftOut.reverse()
            let beside = overhead + openTotal + encodedSize(.array(openLeftOut.map { .string($0) }))
            let before = working.count
            while first < items.count, beside + pageBytes > frameBytes, !(keepOne && first == items.count - 1) {
                if isWorking(snapshot.items[first].item) { working.append((snapshot.items[first], sizes[first])) }
                pageBytes -= sizes[first]
                first += 1
            }
            if working.count == before { break }
        }
        shape["open_items"] = .array(open.map(json))
        shape["open_items_left_out"] = .array(openLeftOut.map { .string($0) })
        let kept = Array(snapshot.items[first...])
        let keptItemIDs = Set(kept.map(\.item.itemID))
        let keptIDs = Set((kept + carried + open).map(\.item.turnID))
        let keptTurns = snapshot.turns.filter { keptIDs.contains($0.turnID) }
        shape["items"] = .array(Array(items[first...]))
        shape["turns"] = .array(keptTurns.map(json))
        shape["request_items"] = .array(carried.filter { !keptItemIDs.contains($0.item.itemID) }.map(json))
        let sentIDs = keptItemIDs.union(open.map(\.item.itemID))
        shape["request_items_left_out"] = .array(notCarried.filter { !sentIDs.contains($0) }.map { .string($0) })
        if first > 0 {
            let launched = keptItemIDs.union((carried + open).map(\.item.itemID))
            let woke = Set(keptTurns.compactMap { $0.cause?.taskID })
            shape["tasks"] = .array(snapshot.tasks.filter { task in
                task.status.isLive || woke.contains(task.taskID) || task.itemID.map(launched.contains) == true
            }.map(taskJSON))
        }
        let hasMore = snapshot.hasMoreBefore || first > 0
        shape["has_more_before"] = .bool(hasMore)
        if hasMore {
            // From the oldest item kept, or past every item dropped.
            let next = kept.first?.ordinal ?? ((snapshot.items.last?.ordinal ?? 0) + 1)
            shape["before_ordinal"] = .int(Int(next))
        }
        return shape
    }

    /// Any contract value as JSON.
    static func json<T: Encodable>(_ value: T) -> JSONValue {
        guard let data = try? JSONEncoder().encode(value),
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else { return .null }
        return decoded
    }

    private static func encodedSize(_ value: JSONValue) -> Int {
        (try? JSONEncoder().encode(value))?.count ?? 0
    }
}
