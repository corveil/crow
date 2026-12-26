import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// crow#1620: committed SDK events reach the browsers that follow a session,
/// from a cursor, with no gap and no duplicate. Every store is a temporary
/// directory (ADR 0012).
@Suite("AgentEventHub")
struct AgentEventHubTests {

    // MARK: - Fixture

    /// A store in its own temporary directory.
    struct TempStore {
        let directory: URL
        let store: AgentEventStore

        init(retention: AgentEventRetention = .standard, now: @escaping @Sendable () -> Date = { Date() }) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-hub-\(UUID().uuidString)")
            store = try AgentEventStore(directory: directory, retention: retention, now: now)
        }

        func cleanUp() async {
            await store.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// One connection's writer: every frame, decoded. Frames are written at
    /// once unless `holding`.
    final class Wire: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [RPCOutboundFrame] = []
        private var holding = false

        init(holding: Bool = false) { self.holding = holding }

        var send: AgentEventHub.Send {
            { [self] frame in
                let write = lock.withLock { () -> Bool in
                    frames.append(frame)
                    return !holding
                }
                if write { frame.written?() }
            }
        }

        var all: [[String: JSONValue]] {
            lock.withLock { frames }.compactMap {
                try? JSONDecoder().decode([String: JSONValue].self, from: Data($0.text.utf8))
            }
        }

        /// Writes everything held so far.
        func drain() {
            let held = lock.withLock { () -> [RPCOutboundFrame] in
                holding = false
                return frames
            }
            for frame in held { frame.written?() }
        }

        func result(id: Int) -> [String: JSONValue]? {
            all.first { $0["id"]?.intValue == id }?["result"]?.objectValue
        }

        func error(id: Int) -> String? {
            all.first { $0["id"]?.intValue == id }?["error"]?.objectValue?["message"]?.stringValue
        }

        /// The error's JSON-RPC `data`, nil when it has none.
        func errorData(id: Int) -> JSONValue? {
            all.first { $0["id"]?.intValue == id }?["error"]?.objectValue?["data"]
        }

        /// Push frames (no `id`), as (method, params).
        var pushes: [(method: String, params: [String: JSONValue])] {
            all.filter { $0["id"] == nil }.compactMap { frame in
                guard let method = frame["method"]?.stringValue, let params = frame["params"]?.objectValue else { return nil }
                return (method, params)
            }
        }

        var pushedSeqs: [Int] { pushes.compactMap { $0.params["session_seq"]?.intValue } }
    }

    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T
        init(_ value: T) { stored = value }
        var value: T {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// A clock the test advances: each `sleep` waits until `fire`.
    final class ManualSleep: @unchecked Sendable {
        private let lock = NSLock()
        private var waiters: [CheckedContinuation<Void, Never>] = []

        var sleep: AgentEventHub.Sleep {
            { [self] _ in
                await withCheckedContinuation { continuation in lock.withLock { waiters.append(continuation) } }
                try Task.checkCancellation()
            }
        }

        var waiting: Int { lock.withLock { waiters.count } }

        func fire() {
            let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                defer { waiters = [] }
                return waiters
            }
            for continuation in ready { continuation.resume() }
        }
    }

    /// Holds whoever waits until it opens.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        var waiting: Bool { lock.withLock { !waiters.isEmpty } }

        func wait() async {
            await withCheckedContinuation { continuation in
                let now = lock.withLock { () -> Bool in
                    if opened { return true }
                    waiters.append(continuation)
                    return false
                }
                if now { continuation.resume() }
            }
        }

        func open() {
            let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                opened = true
                defer { waiters = [] }
                return waiters
            }
            for continuation in ready { continuation.resume() }
        }
    }

    static func event(_ session: UUID, _ body: AgentRuntimeEventBody, seq: Int64? = nil) -> AgentRuntimeEvent {
        AgentRuntimeEvent(sessionID: session, sessionSeq: seq, at: "2026-12-08T00:00:00.000Z", body: body)
    }

    static func notice(_ text: String = "n") -> AgentRuntimeEventBody {
        .notice(AgentRuntimeNotice(level: .info, code: "test", text: text))
    }

    static func running(_ item: String, _ text: String, status: AgentItemStatus = .running) -> AgentRuntimeEventBody {
        .itemUpserted(AgentRuntimeItem(itemID: item, turnID: "t1", kind: .assistantMessage, status: status, text: text))
    }

    /// Commits `bodies` to the store as crowd's own events.
    @discardableResult
    static func append(_ store: AgentEventStore, _ session: UUID, _ bodies: [AgentRuntimeEventBody]) async throws -> [AgentStoredEvent] {
        let inputs = bodies.map { AgentEventInput(eventID: "crowd:\(UUID().uuidString)", event: event(session, $0)) }
        return try await store.append(session: session, events: inputs).stored
    }

    /// A stored event with its sequence, for publishing straight to a hub.
    static func stored(_ session: UUID, _ seq: Int64, _ body: AgentRuntimeEventBody) -> AgentStoredEvent {
        AgentStoredEvent(eventID: "crowd:\(seq)", event: event(session, body, seq: seq))
    }

    static func subscribe(
        _ hub: AgentEventHub, _ wire: Wire, connection: UUID, session: UUID, after: Int? = nil,
        maxBytes: JSONValue? = nil, id: Int = 1
    ) async {
        var params: [String: JSONValue] = ["session_id": .string(session.uuidString)]
        if let maxBytes { params["max_bytes"] = maxBytes }
        if let after { params["after_session_seq"] = .int(after) }
        await hub.handle(
            JSONRPCRequest(id: id, method: AgentEventHub.subscribeMethod, params: params),
            connection: connection, send: wire.send)
    }

    static func eventSeqs(_ result: [String: JSONValue]?) -> [Int] {
        (result?["events"]?.arrayValue ?? []).compactMap { $0.objectValue?["session_seq"]?.intValue }
    }

    /// The text of `item` a client ends with, applying the frames in order.
    static func clientText(_ pushes: [(method: String, params: [String: JSONValue])], item: String) -> String? {
        var text: String?
        for (method, params) in pushes {
            switch method {
            case AgentEventHub.eventMethod:
                let event = params["event"]?.objectValue
                if event?["type"]?.stringValue == "item.upserted",
                   event?["payload"]?.objectValue?["item_id"]?.stringValue == item {
                    text = event?["payload"]?.objectValue?["text"]?.stringValue
                }
            case AgentEventHub.deltaMethod where params["item_id"]?.stringValue == item:
                let current = text ?? ""
                guard current.utf16.count == params["offset"]?.intValue else { return nil }
                text = current + (params["text"]?.stringValue ?? "")
            default:
                break
            }
        }
        return text
    }

    // MARK: - Subscribe

    @Test("replay then live: events committed during the subscribe arrive once, in order")
    func replayThenLiveNoGapNoDuplicate() async throws {
        let temp = try TempStore()
        let session = UUID()
        try await Self.append(temp.store, session, [Self.notice(), Self.notice(), Self.notice()])
        let hubBox = Box<AgentEventHub?>(nil)
        let late = Box<[AgentStoredEvent]>([])
        let hub = AgentEventHub(store: temp.store, afterRegistering: { _ in
            // Committed and published while the subscribe reads: buffered,
            // then dropped as part of the replay.
            let four = try! await Self.append(temp.store, session, [Self.notice("4")])
            await hubBox.value?.publish(session: session, events: four)
            // Committed now, published only once the stream is live.
            late.value = try! await Self.append(temp.store, session, [Self.notice("5")])
        })
        hubBox.value = hub
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session, after: 2)

        let result = try #require(wire.result(id: 1))
        #expect(result["mode"]?.stringValue == "replay")
        #expect(result["high_water"]?.intValue == 5)
        #expect(Self.eventSeqs(result) == [3, 4, 5])
        #expect(wire.pushes.isEmpty, "the buffered event was in the replay")

        // The late publish of 5 is at or below the mark: dropped.
        await hub.publish(session: session, events: late.value)
        let six = try await Self.append(temp.store, session, [Self.notice("6")])
        await hub.publish(session: session, events: six)
        #expect(wire.pushedSeqs == [6])
        #expect(wire.pushes.first?.params["prev_session_seq"]?.intValue == 5)
        // The response went out before any push.
        #expect(wire.all.first?["id"]?.intValue == 1)
        await temp.cleanUp()
    }

    @Test("a snapshot instead of a replay: no cursor, one past the mark, one pruned, too many, too large")
    func snapshotTriggers() async throws {
        let temp = try TempStore()
        let session = UUID()
        let long = String(repeating: "x", count: 600)
        try await Self.append(temp.store, session, [Self.notice(long), Self.notice(long), Self.notice(long), Self.notice(long)])
        var limits = AgentEventHub.Limits()
        limits.replayEvents = 2
        limits.replayBytes = 1_000
        let hub = AgentEventHub(store: temp.store, limits: limits)

        func mode(after: Int?) async -> (String?, Int?) {
            let wire = Wire()
            await Self.subscribe(hub, wire, connection: UUID(), session: session, after: after)
            let result = wire.result(id: 1)
            return (result?["mode"]?.stringValue, result?["high_water"]?.intValue)
        }
        #expect(await mode(after: nil) == ("snapshot", 4), "no cursor")
        #expect(await mode(after: 9) == ("snapshot", 4), "a cursor past the high-water mark")
        #expect(await mode(after: 0) == ("snapshot", 4), "more events than a replay holds")
        #expect(await mode(after: 3) == ("replay", 4), "one event fits")
        #expect(await mode(after: 4) == ("replay", 4), "nothing to replay")
        // Two events fit by count, but not by size.
        #expect(await mode(after: 2) == ("snapshot", 4), "a replay larger than its byte limit")

        // A cursor older than the pruned-through mark.
        let pruned = try TempStore(
            retention: AgentEventRetention(eventAge: 0, minimumEventsPerSession: 2, receiptAge: 3_600),
            now: { Date().addingTimeInterval(60) })
        try await Self.append(pruned.store, session, (1...5).map { Self.notice("\($0)") })
        _ = try await pruned.store.prune()
        #expect(try await pruned.store.streamMarks(session: session).prunedThrough == 3)
        let prunedHub = AgentEventHub(store: pruned.store)
        let wire = Wire()
        await Self.subscribe(prunedHub, wire, connection: UUID(), session: session, after: 1)
        #expect(wire.result(id: 1)?["mode"]?.stringValue == "snapshot")
        let again = Wire()
        await Self.subscribe(prunedHub, again, connection: UUID(), session: session, after: 3)
        #expect(Self.eventSeqs(again.result(id: 1)) == [4, 5])
        await temp.cleanUp()
        await pruned.cleanUp()
    }

    @Test("a snapshot holds the status, open requests and newest items, fits one frame, and pages older ones")
    func snapshotFitsAFrame() async throws {
        let temp = try TempStore()
        let session = UUID()
        let big = String(repeating: "y", count: 3_000)
        try await Self.append(temp.store, session, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running)),
        ] + (1...6).map { Self.running("i\($0)", big, status: .completed) })
        var limits = AgentEventHub.Limits()
        limits.frameBytes = 10_000
        let hub = AgentEventHub(store: temp.store, limits: limits)
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session)
        let result = try #require(wire.result(id: 1))
        let snapshot = try #require(result["snapshot"]?.objectValue)
        let items = snapshot["items"]?.arrayValue ?? []
        #expect(result["mode"]?.stringValue == "snapshot")
        #expect(result["high_water"]?.intValue == 7)
        #expect(snapshot["status"] != nil && snapshot["status"] != .null)
        #expect(snapshot["open_requests"]?.arrayValue != nil)
        #expect(!items.isEmpty && items.count < 6)
        #expect(snapshot["has_more_before"]?.boolValue == true)
        let ids = items.compactMap { $0.objectValue?["item"]?.objectValue?["item_id"]?.stringValue }
        #expect(ids.last == "i6", "the newest items are kept")
        let oldest = try #require(items.first?.objectValue?["ordinal"]?.intValue)
        #expect(snapshot["before_ordinal"]?.intValue == oldest)
        let encoded = try JSONEncoder().encode(wire.all.first ?? [:])
        #expect(encoded.count <= limits.frameBytes)
        await temp.cleanUp()
    }

    /// A Manager that fanned out (crow#1732): two prompts and a task tool
    /// call in the main conversation, `subagentItems` items in that
    /// subagent's thread, then the main conversation's reply.
    static func subagentHeavy(_ store: AgentEventStore, _ session: UUID, subagentItems: Int) async throws {
        func item(_ id: String, parent: String? = nil, _ kind: AgentItemKind, _ text: String? = nil) -> AgentRuntimeEventBody {
            .itemUpserted(AgentRuntimeItem(
                itemID: id, turnID: "t1", parentItemID: parent, kind: kind, status: .completed, text: text,
                toolName: kind == .toolCall ? "Task" : nil, toolKind: kind == .toolCall ? .task : nil))
        }
        try await append(store, session, [
            item("prompt:context", .userMessage, "Workspace context"),
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running, userItemID: "prompt:context")),
            item("prompt:release", .userMessage, "/crow-release-review corveil"),
            item("task", .toolCall),
        ] + (1...subagentItems).map { item("sub:\($0)", parent: "task", .assistantMessage, "Studying \($0)") }
            + [item("reply", .assistantMessage, "Ready for release.")])
    }

    static func itemIDs(_ page: [String: JSONValue]?) -> [String] {
        (page?["items"]?.arrayValue ?? []).compactMap { $0.objectValue?["item"]?.objectValue?["item_id"]?.stringValue }
    }

    @Test("max_bytes makes the first page small, only for a reader that holds nothing; without it the page is as before")
    func aSmallFirstPage() async throws {
        let temp = try TempStore()
        let session = UUID()
        let text = String(repeating: "y", count: 3_000)
        try await Self.append(temp.store, session, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running)),
        ] + (1...200).map { Self.running("i\($0)", text, status: .completed) })
        let hub = AgentEventHub(store: temp.store)

        func page(after: Int? = nil, _ maxBytes: JSONValue?) async throws -> [String: JSONValue] {
            let wire = Wire()
            await Self.subscribe(hub, wire, connection: UUID(), session: session, after: after, maxBytes: maxBytes)
            return try #require(wire.result(id: 1)?["snapshot"]?.objectValue, "\(wire.error(id: 1) ?? "")")
        }
        let small = try await page(.int(64 << 10))
        let ids = Self.itemIDs(small)
        #expect(ids.count > 10 && ids.count < 30)
        #expect(ids == (201 - ids.count...200).map { "i\($0)" }, "the newest items")
        #expect(try JSONEncoder().encode(small).count < 80 << 10)
        #expect(small["has_more_before"]?.boolValue == true)
        #expect(small["before_ordinal"]?.intValue == small["items"]?.arrayValue?.first?.objectValue?["ordinal"]?.intValue)

        // An older browser sends none, and one past the frame is the frame.
        #expect(Self.itemIDs(try await page(nil)).count == 200)
        #expect(Self.itemIDs(try await page(.null)).count == 200)
        #expect(Self.itemIDs(try await page(.int(1 << 30))).count == 200)
        // Smaller than any item: the newest one all the same.
        #expect(Self.itemIDs(try await page(.int(1))) == ["i200"])
        // Beside a cursor the reader holds items, so it gets the full page.
        #expect(Self.itemIDs(try await page(after: 1, .int(64 << 10))).count == 200)

        for bad: JSONValue in [.int(0), .int(-1), .string("64"), .bool(true)] {
            let wire = Wire()
            await Self.subscribe(hub, wire, connection: UUID(), session: session, maxBytes: bad)
            #expect(wire.error(id: 1)?.contains("max_bytes") == true, "\(bad)")
        }
        #expect(await hub.subscriberCount(session: session) == 6, "a refused subscribe registers nothing")
        await temp.cleanUp()
    }

    @Test("get-agent-snapshot pages by max_bytes from the first page to the start, each item once, one larger than a page whole")
    @MainActor
    func pagesByBytesWithoutAGap() async throws {
        let temp = try TempStore()
        let session = UUID()
        // Sizes from 100 bytes to 9 KB, and one of 200 KB.
        try await Self.append(temp.store, session, (1...120).map {
            Self.running("i\($0)", String(repeating: "z", count: $0 == 60 ? 200_000 : 100 + ($0 % 10) * 1_000), status: .completed)
        })
        let wire = Wire()
        await Self.subscribe(AgentEventHub(store: temp.store), wire, connection: UUID(), session: session, maxBytes: .int(16 << 10))
        var page = try #require(wire.result(id: 1)?["snapshot"]?.objectValue)
        let appState = AppState()
        appState.sessions = [Session(id: session, name: "sdk", kind: .work, agentRuntime: .sdk)]
        let get = try #require(makeAgentEventsHandlers(store: temp.store, appState: appState)["get-agent-snapshot"])
        let key = JSONValue.string(session.uuidString)
        var seen = Self.itemIDs(page)
        var pages = 1
        while page["has_more_before"]?.boolValue == true, pages < 200 {
            page = try await get(["session_id": key, "max_bytes": .int(16 << 10), "before_ordinal": page["before_ordinal"] ?? .null])
            let ids = Self.itemIDs(page)
            #expect(!ids.isEmpty)
            #expect(try JSONEncoder().encode(page).count < 24 << 10 || ids == ["i60"])
            seen = ids + seen
            pages += 1
        }
        #expect(seen == (1...120).map { "i\($0)" })
        #expect(pages > 20)
        await #expect(throws: (any Error).self) { _ = try await get(["session_id": key, "max_bytes": .int(0)]) }
        await temp.cleanUp()
    }

    @Test("a small first page brings what still runs above it: the turn's open calls and live tasks' calls, not a subagent's")
    @MainActor
    func aSmallFirstPageBringsWhatStillRuns() async throws {
        let temp = try TempStore()
        let session = UUID()
        func call(_ id: String, _ status: AgentItemStatus, turn: String, parent: String? = nil, size: Int = 10) -> AgentRuntimeEventBody {
            .itemUpserted(AgentRuntimeItem(
                itemID: id, turnID: turn, parentItemID: parent, kind: .toolCall, status: status, toolName: "Bash",
                toolKind: .command, input: .object(["command": .string(String(repeating: "m", count: size))])))
        }
        func task(_ id: String, _ status: AgentTaskStatus, item: String) -> AgentRuntimeEventBody {
            .taskUpdated(AgentRuntimeTask(
                taskID: id, kind: .shell, status: status, description: id, itemID: item,
                startedAt: "2026-12-25T10:00:00.000Z", isBackgrounded: true))
        }
        let text = String(repeating: "y", count: 3_000)
        try await Self.append(temp.store, session, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t0", status: .running)),
            // Sent to the background: the call completed, its task runs on.
            call("dev-server", .completed, turn: "t0"), task("task-live", .running, item: "dev-server"),
            call("old-build", .completed, turn: "t0"), task("task-done", .completed, item: "old-build"),
            .turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "t0", status: .completed, usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 1)),
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running)),
            call("running", .running, turn: "t1"), call("finished", .completed, turn: "t1"),
            call("huge", .running, turn: "t1", size: 100_000),
            call("subagent-call", .running, turn: "t1", parent: "running"),
        ] + (1...60).map { Self.running("i\($0)", text, status: .completed) })
        func ids(_ page: [String: JSONValue], _ field: String) -> [String] {
            (page[field]?.arrayValue ?? []).compactMap { $0.objectValue?["item"]?.objectValue?["item_id"]?.stringValue }
        }
        let wire = Wire()
        await Self.subscribe(AgentEventHub(store: temp.store), wire, connection: UUID(), session: session, maxBytes: .int(16 << 10))
        let small = try #require(wire.result(id: 1)?["snapshot"]?.objectValue)
        #expect(!ids(small, "items").contains("running"))
        #expect(ids(small, "open_items") == ["dev-server", "running"], "the huge one has no room; the rest ended, or isn't the main thread's")
        #expect(small["open_items_left_out"] == .array([.string("huge")]), "so it is named")
        #expect((small["turns"]?.arrayValue ?? []).compactMap { $0.objectValue?["turn_id"]?.stringValue } == ["t0", "t1"])

        // A page that holds them doesn't repeat them.
        let full = Wire()
        await Self.subscribe(AgentEventHub(store: temp.store), full, connection: UUID(), session: session)
        let whole = try #require(full.result(id: 1)?["snapshot"]?.objectValue)
        #expect(ids(whole, "items").contains("running"))
        #expect(ids(whole, "open_items").isEmpty)

        // Nor does a read that isn't a subscribe carry them (the Inbox's).
        let appState = AppState()
        appState.sessions = [Session(id: session, name: "sdk", kind: .work, agentRuntime: .sdk)]
        let get = try #require(makeAgentEventsHandlers(store: temp.store, appState: appState)["get-agent-snapshot"])
        #expect(ids(try await get(["session_id": .string(session.uuidString), "limit": .int(1)]), "open_items").isEmpty)
        await temp.cleanUp()
    }

    @Test("what still runs in a page cut to the frame is carried or named, never lost", arguments: [1 << 20, 300_000, 90_000])
    func aCutPageLosesNothingAtWork(frameBytes: Int) async throws {
        let temp = try TempStore()
        let session = UUID()
        let all = (1...160).map { "i\($0)" }
        try await Self.append(temp.store, session, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t0", status: .running)),
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running)),
        ] + all.map {
            .itemUpserted(AgentRuntimeItem(
                itemID: $0, turnID: "t1", kind: .toolCall, status: .running, toolName: "Bash", toolKind: .command,
                input: .object(["command": .string(String(repeating: "m", count: 7_000))])))
        })
        let snapshot = try await temp.store.snapshot(session: session, maxBytes: frameBytes, carryOpen: true)
        let openBytes = AgentEventHub.Limits().openItemBytes
        let page = AgentEventsRPC.fit(snapshot, frameBytes: frameBytes, keepOne: true, openBytes: openBytes)
        func ids(_ field: String) -> [String] {
            (page[field]?.arrayValue ?? []).compactMap { $0.objectValue?["item"]?.objectValue?["item_id"]?.stringValue }
        }
        let items = ids("items")
        let open = ids("open_items")
        let named = (page["open_items_left_out"]?.arrayValue ?? []).compactMap(\.stringValue)
        #expect(items.count < snapshot.items.count, "the frame cuts the store's page")
        #expect(named + open + items == all, "each once: the page, the newest above it that fit, then the names")
        #expect(open.count == 9, "64 KB of them")
        #expect(try JSONEncoder().encode(JSONValue.object(page)).count <= frameBytes)

        // A read that carries none (`get-agent-snapshot`) names none either.
        let plain = AgentEventsRPC.fit(snapshot, frameBytes: frameBytes, keepOne: true)
        #expect(plain["open_items"] == .array([]))
        #expect(plain["open_items_left_out"] == .array([]))
        await temp.cleanUp()
    }

    @Test("the subscribe answer is the main conversation's newest page, however many items its subagents have (crow#1732)")
    func snapshotIsTheMainConversationsPage() async throws {
        let temp = try TempStore()
        let session = UUID()
        try await Self.subagentHeavy(temp.store, session, subagentItems: 250)
        let hub = AgentEventHub(store: temp.store)
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session)
        let result = try #require(wire.result(id: 1))
        #expect(result["mode"]?.stringValue == "snapshot")
        let snapshot = try #require(result["snapshot"]?.objectValue)
        #expect(snapshot["thread_id"]?.stringValue == AgentProjection.mainThreadID)
        #expect(Self.itemIDs(snapshot) == ["prompt:context", "prompt:release", "task", "reply"],
                "the first prompts, not the subagent's newest 200 items")
        #expect(snapshot["has_more_before"]?.boolValue == false)
        #expect(snapshot["before_ordinal"] == .null)
        await temp.cleanUp()
    }

    @Test("get-agent-snapshot pages one thread by thread_id, names it, and refuses a malformed one (crow#1732)")
    @MainActor
    func getAgentSnapshotPagesAThread() async throws {
        let temp = try TempStore()
        let session = UUID()
        let appState = AppState()
        appState.sessions = [Session(id: session, name: "sdk", kind: .work, agentRuntime: .sdk)]
        try await Self.subagentHeavy(temp.store, session, subagentItems: 25)
        let get = try #require(makeAgentEventsHandlers(store: temp.store, appState: appState)["get-agent-snapshot"])
        let key = JSONValue.string(session.uuidString)

        // No thread_id: the main conversation, as before.
        let main = try await get(["session_id": key])
        #expect(main["thread_id"]?.stringValue == "main")
        #expect(Self.itemIDs(main) == ["prompt:context", "prompt:release", "task", "reply"])
        #expect(main["task_list"] != nil)

        // The subagent's thread, ten at a time, back to its start.
        var seen: [String] = []
        var before: JSONValue = .null
        var pages = 0
        repeat {
            let page = try await get(["session_id": key, "thread_id": .string("task"), "limit": .int(10), "before_ordinal": before])
            #expect(page["thread_id"]?.stringValue == "task")
            #expect(page["session_id"]?.stringValue == session.uuidString)
            #expect(page["task_list"] == .null, "only the main conversation's newest page carries the task list")
            seen = Self.itemIDs(page) + seen
            pages += 1
            before = page["has_more_before"]?.boolValue == true ? page["before_ordinal"] ?? .null : .null
        } while before != .null && pages < 10
        #expect(pages == 3)
        #expect(seen == (1...25).map { "sub:\($0)" })

        for bad: JSONValue in [.string(""), .int(4), .bool(true)] {
            await #expect(throws: (any Error).self, "thread_id \(bad)") {
                _ = try await get(["session_id": key, "thread_id": bad])
            }
        }
        // `null` is the default.
        #expect(try await get(["session_id": key, "thread_id": .null])["thread_id"]?.stringValue == "main")
        await temp.cleanUp()
    }

    @Test("a snapshot carries the current task list even when its item is older than the page (crow#1628)")
    func snapshotCarriesTheTaskList() async throws {
        let temp = try TempStore()
        let session = UUID()
        let big = String(repeating: "y", count: 3_000)
        let list = AgentRuntimeItem(
            itemID: "list", turnID: "t1", kind: .todoList, status: .running,
            todos: [AgentRuntimeTodo(content: "Ship it", status: .inProgress, activeForm: "Shipping it")])
        try await Self.append(temp.store, session, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running)),
            .itemUpserted(list),
        ] + (1...6).map { Self.running("i\($0)", big, status: .completed) })
        var limits = AgentEventHub.Limits()
        limits.frameBytes = 10_000
        let hub = AgentEventHub(store: temp.store, limits: limits)
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session)
        let snapshot = try #require(wire.result(id: 1)?["snapshot"]?.objectValue)
        let ids = (snapshot["items"]?.arrayValue ?? []).compactMap { $0.objectValue?["item"]?.objectValue?["item_id"]?.stringValue }
        #expect(!ids.contains("list"), "the page is the newest items")
        let taskList = try #require(snapshot["task_list"]?.objectValue)
        #expect(taskList["item"]?.objectValue?["item_id"]?.stringValue == "list")
        #expect(taskList["item"]?.objectValue?["todos"]?.arrayValue?.count == 1)
        #expect(try JSONEncoder().encode(wire.all.first ?? [:]).count <= limits.frameBytes)
        await temp.cleanUp()
    }

    @Test("a snapshot carries the tokens every turn used, even the turns it leaves out to fit (crow#1873)")
    @MainActor
    func snapshotCarriesTheSessionsUsage() async throws {
        let temp = try TempStore()
        let session = UUID()
        let big = String(repeating: "y", count: 3_000)
        var bodies: [AgentRuntimeEventBody] = []
        for n in 1...4 {
            bodies.append(.turnStarted(AgentRuntimeTurnStarted(turnID: "t\(n)", status: .running)))
            bodies.append(.itemUpserted(AgentRuntimeItem(
                itemID: "i\(n)", turnID: "t\(n)", kind: .assistantMessage, status: .completed, text: big)))
            bodies.append(.turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "t\(n)", status: .completed,
                usage: AgentRuntimeTurnUsage(totalInputTokens: 1_000 * n, outputTokens: 10 * n), durationMs: 500)))
        }
        try await Self.append(temp.store, session, bodies)
        var limits = AgentEventHub.Limits()
        limits.frameBytes = 10_000
        let hub = AgentEventHub(store: temp.store, limits: limits)
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session)
        let snapshot = try #require(wire.result(id: 1)?["snapshot"]?.objectValue)
        #expect(snapshot["has_more_before"]?.boolValue == true)
        let turns = (snapshot["turns"]?.arrayValue ?? []).compactMap { $0.objectValue?["turn_id"]?.stringValue }
        #expect(!turns.contains("t1"), "the page leaves the first turn out")
        #expect(snapshot["usage_total"] == .object(["tokens": .int(10_100)]))

        // get-agent-snapshot: on the newest page, not an older one.
        let appState = AppState()
        appState.sessions = [Session(id: session, name: "sdk", kind: .work, agentRuntime: .sdk)]
        let get = try #require(makeAgentEventsHandlers(store: temp.store, appState: appState)["get-agent-snapshot"])
        let key = JSONValue.string(session.uuidString)
        #expect(try await get(["session_id": key, "limit": .int(1)])["usage_total"]?.objectValue?["tokens"]?.intValue == 10_100)
        #expect(try await get(["session_id": key, "before_ordinal": .int(2)])["usage_total"] == .null)
        await temp.cleanUp()
    }

    @Test("a snapshot carries every file a request covers, its own call first when the frame is tight (crow#1873)")
    func snapshotCarriesEveryFileOfARequest() async throws {
        let session = UUID()
        let base = AgentRuntimeID.Codex.item(threadID: "th", itemID: "call_patch")
        let diff = String(repeating: "+line\n", count: 400)
        func file(_ index: Int) -> AgentRuntimeEventBody {
            .itemUpserted(AgentRuntimeItem(
                itemID: AgentRuntimeID.file(base, index: index), turnID: "t1", kind: .toolCall, status: .waiting,
                toolName: "apply_patch", toolKind: .fileChange,
                input: .object(["file_path": .string("/w/file\(index).ts"), "kind": .string("update"),
                                "diff": .string(diff)])))
        }
        let request = AgentRuntimeRequest(
            requestID: "request:codex:th:call_patch", itemID: base, turnID: "t1", kind: .fileChange, status: .pending,
            responseCapability: .live(supportsFeedback: true), createdAt: "2026-12-22T18:00:00.000Z",
            toolName: "apply_patch")
        func carried(frameBytes: Int) async throws -> (carried: [String], leftOut: [String]) {
            let temp = try TempStore()
            try await Self.append(temp.store, session, [
                .turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running)),
                file(0), file(1), file(2), .requestOpened(request),
            ] + (1...3).map { Self.running("reply\($0)", "Waiting", status: .completed) })
            var limits = AgentEventHub.Limits()
            limits.frameBytes = frameBytes
            limits.snapshotItems = 1
            let hub = AgentEventHub(store: temp.store, limits: limits)
            let wire = Wire()
            await Self.subscribe(hub, wire, connection: UUID(), session: session)
            let snapshot = try #require(wire.result(id: 1)?["snapshot"]?.objectValue)
            await temp.cleanUp()
            return ((snapshot["request_items"]?.arrayValue ?? [])
                .compactMap { $0.objectValue?["item"]?.objectValue?["item_id"]?.stringValue },
                (snapshot["request_items_left_out"]?.arrayValue ?? []).compactMap(\.stringValue))
        }
        let roomy = try await carried(frameBytes: 1_048_576)
        #expect(roomy.carried == [base, "\(base)#1", "\(base)#2"], "every file, oldest first")
        #expect(roomy.leftOut.isEmpty)
        // Room for one call (about 3.2 KB each, a quarter of the frame): the
        // request's own, not the newest file. The files left out are named, so
        // the card says its list is incomplete.
        let tight = try await carried(frameBytes: 16_000)
        #expect(tight.carried == [base])
        #expect(tight.leftOut == ["\(base)#1", "\(base)#2"])
    }

    @Test("a change with more files than crowd reads for a request has them counted (crow#1873 review)")
    func snapshotCountsTheFilesOfALargeChange() async throws {
        let temp = try TempStore()
        let session = UUID()
        let base = AgentRuntimeID.Codex.item(threadID: "th", itemID: "call_patch")
        let files: [AgentRuntimeEventBody] = (0..<300).map { index in
            .itemUpserted(AgentRuntimeItem(
                itemID: AgentRuntimeID.file(base, index: index), turnID: "t1", kind: .toolCall, status: .waiting,
                toolName: "apply_patch", toolKind: .fileChange,
                input: .object(["file_path": .string("/w/f\(index).ts"), "kind": .string("update")])))
        }
        let request = AgentRuntimeRequest(
            requestID: "request:codex:th:call_patch", itemID: base, turnID: "t1", kind: .fileChange, status: .pending,
            responseCapability: .live(supportsFeedback: true), createdAt: "2026-12-22T18:00:00.000Z",
            toolName: "apply_patch")
        try await Self.append(temp.store, session, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running)),
        ] + files + [.requestOpened(request)])
        var limits = AgentEventHub.Limits()
        limits.frameBytes = 4_194_304
        limits.snapshotItems = 1
        let hub = AgentEventHub(store: temp.store, limits: limits)
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session)
        let snapshot = try #require(wire.result(id: 1)?["snapshot"]?.objectValue)
        let carried = (snapshot["request_items"]?.arrayValue ?? [])
            .compactMap { $0.objectValue?["item"]?.objectValue?["item_id"]?.stringValue }
        // The page holds the newest file, #299; the request carries the first
        // 256 and counts all 300, naming none of the rest.
        #expect(carried.count == 256)
        #expect(carried.first == base)
        #expect(snapshot["request_items_left_out"] == .array([]))
        #expect(snapshot["request_file_counts"] == .object([base: .int(300)]))
        await temp.cleanUp()
    }

    @Test("a change within crowd's limit has no file count (crow#1873 review)")
    func snapshotCountsNoFilesOfASmallChange() async throws {
        let temp = try TempStore()
        let session = UUID()
        try await Self.append(temp.store, session, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running)),
            Self.running("reply1", "Waiting", status: .completed),
        ])
        let hub = AgentEventHub(store: temp.store, limits: AgentEventHub.Limits())
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session)
        let snapshot = try #require(wire.result(id: 1)?["snapshot"]?.objectValue)
        #expect(snapshot["request_file_counts"] == .object([:]))
        await temp.cleanUp()
    }

    @Test("a snapshot carries each open request's call and the calls above it, wherever they sit (crow#1732)")
    @MainActor
    func snapshotCarriesTheOpenRequestsCalls() async throws {
        let temp = try TempStore()
        let session = UUID()
        let big = String(repeating: "y", count: 3_000)
        let launch = AgentRuntimeItem(
            itemID: "task", turnID: "t1", kind: .toolCall, status: .running, toolName: "Task", toolKind: .task,
            input: .object(["description": .string("Study the release notes")]))
        let call = AgentRuntimeItem(
            itemID: "sub:bash", turnID: "t1", parentItemID: "task", kind: .toolCall, status: .running,
            toolName: "Bash", toolKind: .command, input: .object(["command": .string("rm -rf build/")]))
        let request = AgentRuntimeRequest(
            requestID: "req-1", itemID: "sub:bash", turnID: "t1", kind: .command, status: .pending,
            responseCapability: .live(supportsFeedback: true), createdAt: "2026-12-11T18:00:00.000Z", toolName: "Bash")
        try await Self.append(temp.store, session, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running)),
            .itemUpserted(launch), .itemUpserted(call), .requestOpened(request),
        ] + (1...6).map { Self.running("i\($0)", big, status: .completed) })
        func carried(_ page: [String: JSONValue]?) -> [String] {
            (page?["request_items"]?.arrayValue ?? []).compactMap { $0.objectValue?["item"]?.objectValue?["item_id"]?.stringValue }
        }

        // A tight frame: the launch falls out of the page, and comes beside it.
        var limits = AgentEventHub.Limits()
        limits.frameBytes = 10_000
        let tight = Wire()
        await Self.subscribe(AgentEventHub(store: temp.store, limits: limits), tight, connection: UUID(), session: session)
        let snapshot = try #require(tight.result(id: 1)?["snapshot"]?.objectValue)
        #expect(!Self.itemIDs(snapshot).contains("task"), "the page is the newest items")
        #expect(carried(snapshot) == ["task", "sub:bash"])
        let bash = snapshot["request_items"]?.arrayValue?.last?.objectValue
        #expect(bash?["item"]?.objectValue?["input"]?.objectValue?["command"]?.stringValue == "rm -rf build/")
        #expect(bash?["item"]?.objectValue?["parent_item_id"]?.stringValue == "task")
        #expect(bash?["ordinal"]?.intValue != nil, "it goes in by its ordinal")
        #expect((snapshot["turns"]?.arrayValue ?? []).compactMap { $0.objectValue?["turn_id"]?.stringValue } == ["t1"])
        #expect(try JSONEncoder().encode(tight.all.first ?? [:]).count <= limits.frameBytes)

        // Room enough: the launch is in the page, so only the call comes beside it.
        let roomy = Wire()
        await Self.subscribe(AgentEventHub(store: temp.store), roomy, connection: UUID(), session: session)
        let whole = try #require(roomy.result(id: 1)?["snapshot"]?.objectValue)
        #expect(Self.itemIDs(whole).contains("task"))
        #expect(carried(whole) == ["sub:bash"])

        // get-agent-snapshot: on the newest page, not an older one.
        let appState = AppState()
        appState.sessions = [Session(id: session, name: "sdk", kind: .work, agentRuntime: .sdk)]
        let get = try #require(makeAgentEventsHandlers(store: temp.store, appState: appState)["get-agent-snapshot"])
        let key = JSONValue.string(session.uuidString)
        #expect(carried(try await get(["session_id": key])) == ["sub:bash"])
        let older = try await get(["session_id": key, "limit": .int(2), "before_ordinal": .int(6)])
        #expect(carried(older).isEmpty)
        await temp.cleanUp()
    }

    @Test("a snapshot carries the session's harness and capabilities, even once its session.started is pruned (crow#1868)")
    @MainActor
    func snapshotCarriesHarnessAndCapabilities() async throws {
        let temp = try TempStore(
            retention: AgentEventRetention(eventAge: 0, minimumEventsPerSession: 2, receiptAge: 3_600),
            now: { Date().addingTimeInterval(60) })
        let session = UUID()
        let appState = AppState()
        appState.sessions = [Session(id: session, name: "sdk", kind: .work, agentRuntime: .sdk)]
        let get = try #require(makeAgentEventsHandlers(store: temp.store, appState: appState)["get-agent-snapshot"])
        let key = JSONValue.string(session.uuidString)
        func status(_ snapshot: [String: JSONValue]?) -> [String: JSONValue]? { snapshot?["status"]?.objectValue }

        // Before any runner has started the conversation: neither.
        try await Self.append(temp.store, session, [Self.notice("queued")])
        #expect(status(try await get(["session_id": key]))?["harness"] == nil)
        #expect(status(try await get(["session_id": key]))?["capabilities"] == nil)

        try await Self.append(temp.store, session, [
            .sessionStarted(AgentRuntimeSessionStarted(conversationID: "c1", harness: .claude, capabilities: .claude)),
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running)),
            Self.running("i1", "hello", status: .completed),
        ])
        _ = try await temp.store.prune()
        #expect(try await temp.store.streamMarks(session: session).prunedThrough >= 2, "session.started is gone")

        // A browser that joins now gets them from the subscribe snapshot …
        let wire = Wire()
        await Self.subscribe(AgentEventHub(store: temp.store), wire, connection: UUID(), session: session)
        let subscribed = status(wire.result(id: 1)?["snapshot"]?.objectValue)
        #expect(subscribed?["harness"]?.stringValue == "claude")
        #expect(subscribed?["capabilities"] == AgentEventsRPC.json(AgentRuntimeCapabilities.claude))
        // … and from get-agent-snapshot.
        let read = status(try await get(["session_id": key]))
        #expect(read?["harness"]?.stringValue == "claude")
        #expect(read?["capabilities"] == AgentEventsRPC.json(AgentRuntimeCapabilities.claude))

        // A later start's replace them.
        try await Self.append(temp.store, session, [
            .sessionStarted(AgentRuntimeSessionStarted(conversationID: "thr_1", harness: .codex, capabilities: .codex)),
        ])
        let codex = status(try await get(["session_id": key]))
        #expect(codex?["harness"]?.stringValue == "codex")
        #expect(codex?["capabilities"] == AgentEventsRPC.json(AgentRuntimeCapabilities.codex))
        #expect(codex?["capabilities"]?.objectValue?["components"]?.objectValue?["supported"] == .bool(false))
        await temp.cleanUp()
    }

    @Test("a snapshot carries the live tasks and the ended ones its items launched, an ended one without its summary (crow#1698)")
    func snapshotCarriesTasks() async throws {
        let temp = try TempStore()
        let session = UUID()
        let call = AgentRuntimeItem(
            itemID: "call", turnID: "t1", kind: .toolCall, status: .completed, toolName: "Bash", toolKind: .command)
        let ended = AgentRuntimeTask(
            taskID: "done", kind: .shell, status: .completed, description: "Build", itemID: "call",
            startedAt: "2026-12-10T10:00:00.000Z", endedAt: "2026-12-10T10:01:00.000Z",
            summary: "Background command \"Build\" completed (exit code 0)",
            usage: AgentRuntimeTaskUsage(durationMs: 60_000), isBackgrounded: true)
        let live = AgentRuntimeTask(
            taskID: "live", kind: .subagent, status: .running, description: "Listing open PRs",
            itemID: "elsewhere", startedAt: "2026-12-10T10:00:00.000Z", isBackgrounded: true)
        let other = AgentRuntimeTask(
            taskID: "other", kind: .shell, status: .completed, description: "Old", itemID: "not-in-page",
            startedAt: "2026-12-10T09:00:00.000Z", endedAt: "2026-12-10T09:01:00.000Z", isBackgrounded: true)
        try await Self.append(temp.store, session, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running)),
            .itemUpserted(call), .taskUpdated(ended), .taskUpdated(live), .taskUpdated(other),
        ])
        let hub = AgentEventHub(store: temp.store)
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session)
        let snapshot = try #require(wire.result(id: 1)?["snapshot"]?.objectValue)
        let tasks = (snapshot["tasks"]?.arrayValue ?? []).compactMap(\.objectValue)
        #expect(tasks.map { $0["task_id"]?.stringValue } == ["done", "live"])
        let done = try #require(tasks.first)
        #expect(done["item_id"]?.stringValue == "call")
        #expect(done["status"]?.stringValue == "completed")
        #expect(done["summary"] == nil && done["usage"] == nil, "its call's output holds the summary")
        #expect(tasks.last?["description"]?.stringValue == "Listing open PRs")
        await temp.cleanUp()
    }

    @Test("an ended task goes with the item fit drops; a live one stays (crow#1698)")
    func fitDropsTheTasksOfDroppedItems() async throws {
        let temp = try TempStore()
        let session = UUID()
        let big = String(repeating: "y", count: 3_000)
        let call = AgentRuntimeItem(
            itemID: "call", turnID: "t1", kind: .toolCall, status: .completed, toolName: "Bash", toolKind: .command,
            outputText: big)
        let ended = AgentRuntimeTask(
            taskID: "done", kind: .shell, status: .completed, description: "Build", itemID: "call",
            startedAt: "2026-12-10T10:00:00.000Z", endedAt: "2026-12-10T10:01:00.000Z", isBackgrounded: true)
        let live = AgentRuntimeTask(
            taskID: "live", kind: .shell, status: .running, description: "Serve", itemID: "call",
            startedAt: "2026-12-10T10:00:00.000Z", isBackgrounded: true)
        try await Self.append(temp.store, session, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running)),
            .itemUpserted(call), .taskUpdated(ended), .taskUpdated(live),
            Self.running("newer", big, status: .completed),
        ])
        let snapshot = try await temp.store.snapshot(session: session)
        #expect(snapshot.tasks.map(\.taskID) == ["done", "live"])
        let whole = AgentEventsRPC.fit(snapshot, frameBytes: 1_048_576, keepOne: true)
        #expect((whole["tasks"]?.arrayValue ?? []).count == 2)
        let cut = AgentEventsRPC.fit(snapshot, frameBytes: 5_000, keepOne: true)
        let ids = (cut["items"]?.arrayValue ?? []).compactMap { $0.objectValue?["item"]?.objectValue?["item_id"]?.stringValue }
        #expect(ids == ["newer"])
        let tasks = (cut["tasks"]?.arrayValue ?? []).compactMap { $0.objectValue?["task_id"]?.stringValue }
        #expect(tasks == ["live"])
        await temp.cleanUp()
    }

    @Test("an SDK event goes only to the connections subscribed to its session")
    func fanOutBySession() async throws {
        let temp = try TempStore()
        let (one, two) = (UUID(), UUID())
        let hub = AgentEventHub(store: temp.store)
        let (first, second, both) = (Wire(), Wire(), Wire())
        let bothConnection = UUID()
        await Self.subscribe(hub, first, connection: UUID(), session: one)
        await Self.subscribe(hub, second, connection: UUID(), session: two)
        await Self.subscribe(hub, both, connection: bothConnection, session: one)
        await Self.subscribe(hub, both, connection: bothConnection, session: two, id: 2)

        await hub.publish(session: one, events: [Self.stored(one, 1, Self.notice())])
        await hub.publish(session: two, events: [Self.stored(two, 1, Self.notice()), Self.stored(two, 2, Self.notice())])
        #expect(first.pushes.map { $0.params["session_id"]?.stringValue } == [one.uuidString])
        #expect(second.pushes.map { $0.params["session_id"]?.stringValue } == [two.uuidString, two.uuidString])
        #expect(both.pushes.count == 3)
        #expect(await hub.subscriberCount(session: one) == 2)
        await temp.cleanUp()
    }

    @Test("a closed socket's subscriptions are dropped; unsubscribe answers and stops the stream")
    func unsubscribeOnClose() async throws {
        let temp = try TempStore()
        let (one, two) = (UUID(), UUID())
        let hub = AgentEventHub(store: temp.store)
        let wire = Wire()
        let connection = UUID()
        await Self.subscribe(hub, wire, connection: connection, session: one)
        await Self.subscribe(hub, wire, connection: connection, session: two, id: 2)
        await hub.unsubscribeAll(connection: connection)
        #expect(await hub.subscriberCount(session: one) == 0)
        #expect(await hub.subscriberCount(session: two) == 0)
        await hub.publish(session: one, events: [Self.stored(one, 1, Self.notice())])
        #expect(wire.pushes.isEmpty)

        let other = Wire()
        let otherConnection = UUID()
        await Self.subscribe(hub, other, connection: otherConnection, session: one)
        await hub.handle(
            JSONRPCRequest(id: 7, method: AgentEventHub.unsubscribeMethod, params: ["session_id": .string(one.uuidString)]),
            connection: otherConnection, send: other.send)
        #expect(other.result(id: 7)?["ok"]?.boolValue == true)
        await hub.publish(session: one, events: [Self.stored(one, 2, Self.notice())])
        #expect(other.pushes.isEmpty)
        await temp.cleanUp()
    }

    @Test("a subscribe still authorizing when its socket closes registers nothing, and leaves nothing behind")
    func closeDuringSubscribe() async throws {
        let temp = try TempStore()
        let session = UUID()
        let gate = Gate()
        let hub = AgentEventHub(store: temp.store, authorize: { _ in await gate.wait() })
        let wire = Wire()
        let connection = UUID()
        let opening = Task { await Self.subscribe(hub, wire, connection: connection, session: session) }
        #expect(await waitUntil { gate.waiting })
        // The socket closes: crowd drops the connection's subscriptions.
        await hub.unsubscribeAll(connection: connection)
        gate.open()
        await opening.value

        #expect(await hub.subscriberCount(session: session) == 0)
        #expect(wire.error(id: 1) == AgentEventHub.connectionClosed)
        #expect(await hub.openingConnectionCount == 0)
        await hub.publish(session: session, events: [Self.stored(session, 1, Self.notice())])
        #expect(wire.pushes.isEmpty)

        // Another connection subscribes as usual.
        let next = Wire()
        await Self.subscribe(hub, next, connection: UUID(), session: session)
        #expect(next.result(id: 1)?["mode"]?.stringValue == "snapshot")
        #expect(await hub.subscriberCount(session: session) == 1)
        await temp.cleanUp()
    }

    @Test("bad params and a refused session answer with an error and subscribe nothing")
    func subscribeErrors() async throws {
        let temp = try TempStore()
        let session = UUID()
        let hub = AgentEventHub(store: temp.store, authorize: { _ in
            throw DaemonRPCError.applicationError("Session x has never run on the SDK runtime.")
        })
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session)
        #expect(wire.error(id: 1)?.contains("never run on the SDK runtime") == true)
        // Permanent: the browser shows it instead of trying again (crow#1677).
        #expect(wire.errorData(id: 1) == .object(["retry": .bool(false)]))
        await hub.handle(
            JSONRPCRequest(id: 2, method: AgentEventHub.subscribeMethod, params: ["session_id": .string("nope")]),
            connection: UUID(), send: wire.send)
        #expect(wire.error(id: 2) != nil)
        await hub.handle(
            JSONRPCRequest(id: 3, method: AgentEventHub.subscribeMethod,
                           params: ["session_id": .string(session.uuidString), "after_session_seq": .int(-1)]),
            connection: UUID(), send: wire.send)
        #expect(wire.error(id: 3) != nil)
        #expect(await hub.subscriberCount(session: session) == 0)

        let closed = AgentEventHub(store: nil)
        await Self.subscribe(closed, wire, connection: UUID(), session: session, id: 4)
        #expect(wire.error(id: 4) == AgentEventsRPC.storeClosed)
        #expect(wire.errorData(id: 4) == .object(["retry": .bool(false)]))
        await temp.cleanUp()
    }

    // MARK: - Budget

    @Test("a subscriber past its frame budget is dropped with a reset, then resubscribes from its cursor")
    func budgetOverflowResets() async throws {
        let temp = try TempStore()
        let session = UUID()
        var limits = AgentEventHub.Limits()
        limits.queueFrames = 2
        let hub = AgentEventHub(store: temp.store, limits: limits)
        let wire = Wire(holding: true)
        let connection = UUID()
        await Self.subscribe(hub, wire, connection: connection, session: session)
        await hub.publish(session: session, events: (1...4).map { Self.stored(session, $0, Self.notice()) })

        #expect(wire.pushes.map(\.method) == [AgentEventHub.eventMethod, AgentEventHub.eventMethod, AgentEventHub.resetMethod])
        #expect(wire.pushes.last?.params["reason"]?.stringValue == "backlog")
        #expect(await hub.subscriberCount(session: session) == 0)

        // The client catches up from its cursor once its socket drains.
        wire.drain()
        let next = Wire()
        try await Self.append(temp.store, session, (1...4).map { _ in Self.notice() })
        await Self.subscribe(hub, next, connection: connection, session: session, after: 2)
        #expect(Self.eventSeqs(next.result(id: 1)) == [3, 4])
        await temp.cleanUp()
    }

    @Test("bytes count toward the budget, and an event too large for a frame resets the stream")
    func byteBudgetAndOversizeEvent() async throws {
        let temp = try TempStore()
        let session = UUID()
        var limits = AgentEventHub.Limits()
        limits.queueBytes = 2_000
        limits.frameBytes = 4_000
        let hub = AgentEventHub(store: temp.store, limits: limits)
        let held = Wire(holding: true)
        await Self.subscribe(hub, held, connection: UUID(), session: session)
        let text = String(repeating: "b", count: 600)
        await hub.publish(session: session, events: (1...3).map { Self.stored(session, $0, Self.notice(text)) })
        #expect(held.pushes.map(\.method) == [AgentEventHub.eventMethod, AgentEventHub.eventMethod, AgentEventHub.resetMethod])

        let open = Wire()
        await Self.subscribe(hub, open, connection: UUID(), session: session)
        await hub.publish(session: session, events: [
            Self.stored(session, 1, Self.notice()),
            Self.stored(session, 2, Self.notice(String(repeating: "z", count: 5_000))),
            Self.stored(session, 3, Self.notice()),
        ])
        #expect(open.pushes.map(\.method) == [AgentEventHub.eventMethod, AgentEventHub.resetMethod])
        #expect(open.pushes.last?.params["reason"]?.stringValue == "too_large")
        #expect(await hub.subscriberCount(session: session) == 0)
        await temp.cleanUp()
    }

    @Test("an event past one the hub never got resets the subscriber, and the late batch is dropped as sent")
    func gapResetsThenReplays() async throws {
        let temp = try TempStore()
        let session = UUID()
        let hub = AgentEventHub(store: temp.store)
        let wire = Wire()
        let connection = UUID()
        await Self.subscribe(hub, wire, connection: connection, session: session)
        // Two writers: the second's batch (3) reaches the hub before the first's (1–2).
        let early = try await Self.append(temp.store, session, [Self.notice("1"), Self.notice("2")])
        let late = try await Self.append(temp.store, session, [Self.notice("3")])
        await hub.publish(session: session, events: late)
        #expect(wire.pushes.map(\.method) == [AgentEventHub.resetMethod])
        #expect(wire.pushes.last?.params["reason"]?.stringValue == "gap")
        #expect(await hub.subscriberCount(session: session) == 0)

        // The client resubscribes from its cursor; the replay fills the gap.
        let again = Wire()
        await Self.subscribe(hub, again, connection: connection, session: session, after: 0)
        #expect(Self.eventSeqs(again.result(id: 1)) == [1, 2, 3])
        await hub.publish(session: session, events: early)
        #expect(again.pushes.isEmpty, "already in the replay")
        let four = try await Self.append(temp.store, session, [Self.notice("4")])
        await hub.publish(session: session, events: four)
        #expect(again.pushedSeqs == [4])
        await temp.cleanUp()
    }

    // MARK: - Coalescing and deltas

    @Test("50 ms coalescing: one frame per item per window, the final text intact, nothing reordered")
    func coalescingKeepsOrder() async throws {
        let temp = try TempStore()
        let session = UUID()
        let clock = ManualSleep()
        let hub = AgentEventHub(store: temp.store, sleep: clock.sleep)
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session)
        func publish(_ seq: Int64, _ body: AgentRuntimeEventBody) async {
            await hub.publish(session: session, events: [Self.stored(session, seq, body)])
        }

        // A run of one item's snapshots collapses into the newest; another
        // item in between keeps both runs apart.
        await publish(1, Self.running("a", "H"))
        await publish(2, Self.running("a", "He"))
        await publish(3, Self.running("a", "Hel"))
        await publish(4, Self.running("b", "x"))
        await publish(5, Self.running("a", "Hell"))
        #expect(wire.pushes.isEmpty, "waiting out the window")
        #expect(await waitUntil { clock.waiting == 1 })
        clock.fire()
        #expect(await waitUntil { wire.pushes.count == 3 })
        #expect(wire.pushedSeqs == [3, 4, 5])
        #expect(wire.pushes.map { $0.params["prev_session_seq"]?.intValue } == [0, 3, 4])
        #expect(wire.pushes.map(\.method) == [AgentEventHub.eventMethod, AgentEventHub.eventMethod, AgentEventHub.deltaMethod])

        // Any other event flushes the waiting ones first, without the clock.
        await publish(6, Self.running("a", "Hello"))
        await publish(7, Self.running("a", "Hello!"))
        await publish(8, .turnCompleted(AgentRuntimeTurnCompleted(turnID: "t1", status: .completed, usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 1)))
        #expect(wire.pushedSeqs == [3, 4, 5, 7, 8])
        // The completed snapshot changes the status, so it goes in full.
        await publish(9, Self.running("a", "Hello!", status: .completed))
        #expect(await waitUntil { wire.pushedSeqs.count == 6 }, "a completed item isn't coalesced")
        #expect(wire.pushes.last?.method == AgentEventHub.eventMethod)
        #expect(Self.clientText(wire.pushes, item: "a") == "Hello!")
        #expect(Self.clientText(wire.pushes, item: "b") == "x")
        let prevs = wire.pushes.compactMap { $0.params["prev_session_seq"]?.intValue }
        #expect(prevs == [0] + wire.pushedSeqs.dropLast(), "every frame names the one before it")
        await temp.cleanUp()
    }

    @Test("at most the pending limit of updates wait out a window")
    func pendingLimitFlushes() async throws {
        let temp = try TempStore()
        let session = UUID()
        var limits = AgentEventHub.Limits()
        limits.pendingUpdates = 3
        let hub = AgentEventHub(store: temp.store, limits: limits, sleep: ManualSleep().sleep)
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session)
        await hub.publish(session: session, events: [
            Self.stored(session, 1, Self.running("a", "1")),
            Self.stored(session, 2, Self.running("b", "1")),
        ])
        #expect(wire.pushes.isEmpty)
        await hub.publish(session: session, events: [Self.stored(session, 3, Self.running("c", "1"))])
        #expect(wire.pushedSeqs == [1, 2, 3])
        await temp.cleanUp()
    }

    @Test("a text delta only when the text grew and nothing else changed; offsets in UTF-16 units")
    func textDeltaEncoding() {
        func item(_ text: String?, status: AgentItemStatus = .running) -> AgentRuntimeItem {
            AgentRuntimeItem(itemID: "a", turnID: "t", kind: .assistantMessage, status: status, text: text)
        }
        #expect(AgentEventHub.textDelta(from: item("Hel"), to: item("Hello"))! == (3, "lo"))
        #expect(AgentEventHub.textDelta(from: item(nil), to: item("Hi"))! == (0, "Hi"))
        #expect(AgentEventHub.textDelta(from: item("a😀"), to: item("a😀b"))! == (3, "b"))
        #expect(AgentEventHub.textDelta(from: item("e"), to: item("e\u{301}x"))! == (1, "\u{301}x"))
        #expect(AgentEventHub.textDelta(from: nil, to: item("Hi")) == nil, "nothing sent yet")
        #expect(AgentEventHub.textDelta(from: item("Hello"), to: item("Help")) == nil, "changed")
        #expect(AgentEventHub.textDelta(from: item("Hello"), to: item("Hell")) == nil, "shorter")
        #expect(AgentEventHub.textDelta(from: item("Hello"), to: item("Hello")) == nil, "the same")
        #expect(AgentEventHub.textDelta(from: item("Hel"), to: item("Hello", status: .completed)) == nil, "status moved")
    }

    @Test("a delta follows an item.delta event the client also applied")
    func deltaAfterItemDelta() async throws {
        let temp = try TempStore()
        let session = UUID()
        let hub = AgentEventHub(store: temp.store, sleep: ManualSleep().sleep)
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session)
        let delta = AgentRuntimeEventBody.itemDelta(AgentRuntimeItemDelta(itemID: "a", turnID: "t1", stream: .text, text: "lo"))
        await hub.publish(session: session, events: [
            Self.stored(session, 1, Self.running("a", "Hel")),
            Self.stored(session, 2, delta),
            Self.stored(session, 3, Self.running("a", "Hello world")),
            Self.stored(session, 4, Self.notice()),
        ])
        #expect(wire.pushes.map(\.method)
            == [AgentEventHub.eventMethod, AgentEventHub.eventMethod, AgentEventHub.deltaMethod, AgentEventHub.eventMethod])
        #expect(wire.pushes[2].params["offset"]?.intValue == 5)
        #expect(wire.pushes[2].params["text"]?.stringValue == " world")
        await temp.cleanUp()
    }

    // MARK: - Reads

    @Test("get-agent-events pages by cursor, and a pruned cursor gets snapshot_required")
    @MainActor
    func getAgentEventsSnapshotRequired() async throws {
        let temp = try TempStore(
            retention: AgentEventRetention(eventAge: 0, minimumEventsPerSession: 2, receiptAge: 3_600),
            now: { Date().addingTimeInterval(60) })
        let (sdk, terminal) = (UUID(), UUID())
        let appState = AppState()
        appState.sessions = [
            Session(id: sdk, name: "sdk", kind: .work, agentRuntime: .sdk),
            Session(id: terminal, name: "term", kind: .work),
        ]
        try await Self.append(temp.store, sdk, (1...5).map { Self.notice("\($0)") })
        let handlers = makeAgentEventsHandlers(store: temp.store, appState: appState)
        let get = try #require(handlers["get-agent-events"])

        let page = try await get(["session_id": .string(sdk.uuidString), "after_session_seq": .int(1), "limit": .int(2)])
        #expect(Self.eventSeqs(page) == [2, 3])
        #expect(page["high_water"]?.intValue == 5)
        #expect(page["has_more"]?.boolValue == true)
        #expect(page["snapshot_required"]?.boolValue == false)

        _ = try await temp.store.prune()
        let pruned = try await get(["session_id": .string(sdk.uuidString), "after_session_seq": .int(1)])
        #expect(pruned["snapshot_required"]?.boolValue == true)
        #expect(pruned["pruned_through"]?.intValue == 3)
        #expect(pruned["events"]?.arrayValue?.isEmpty == true)

        let getSnapshot = try #require(handlers["get-agent-snapshot"])
        let snapshot = try await getSnapshot(["session_id": .string(sdk.uuidString)])
        #expect(snapshot["high_water"]?.intValue == 5)
        #expect(snapshot["has_more_before"]?.boolValue == false)

        await #expect(throws: (any Error).self) {
            _ = try await get(["session_id": .string(terminal.uuidString)])
        }
        await #expect(throws: (any Error).self) {
            _ = try await get(["session_id": .string(sdk.uuidString), "limit": .int(0)])
        }
        // Over the Unix socket or POST /rpc, the stream methods point at the read.
        let subscribe = try #require(handlers[AgentEventHub.subscribeMethod])
        do {
            _ = try await subscribe(["session_id": .string(sdk.uuidString)])
            Issue.record("subscribe answered outside a WebSocket")
        } catch {
            #expect(error.localizedDescription.contains("get-agent-events"))
        }
        await temp.cleanUp()
    }

    @Test("a session that fell back to the terminal keeps its events readable")
    @MainActor
    func fallenBackSessionStaysReadable() async throws {
        let temp = try TempStore()
        let session = UUID()
        let appState = AppState()
        appState.sessions = [Session(id: session, name: "was-sdk", kind: .work)]
        try await Self.append(temp.store, session, [Self.notice()])
        let get = try #require(makeAgentEventsHandlers(store: temp.store, appState: appState)["get-agent-events"])
        let page = try await get(["session_id": .string(session.uuidString)])
        #expect(Self.eventSeqs(page) == [1])
        await temp.cleanUp()
    }

    // MARK: - The sink

    @Test("commit, then ack, then publish: in session_seq order under concurrent batches")
    func publishOrderUnderConcurrentBatches() async throws {
        let temp = try TempStore()
        let session = UUID()
        let hub = AgentEventHub(store: temp.store)
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session)
        let log = Box<[String]>([])
        let sink = StoreAgentRuntimeEventSink(
            store: temp.store,
            limits: AgentEventBatcher.Limits(maxEvents: 3, maxHold: .milliseconds(2), retryDelay: .milliseconds(20)),
            publish: { session, events in
                log.value.append("publish \(events.map(\.sessionSeq))")
                await hub.publish(session: session, events: events)
            })
        sink.setCommitHandler { commit in log.value.append("ack \(commit.ackThrough.values.reduce(0, +) > 0)") }

        await withTaskGroup(of: Void.self) { group in
            for runner in 0..<4 {
                group.addTask {
                    for seq in 1...10 {
                        let event = Self.event(session, Self.notice("\(runner)-\(seq)"))
                        await sink.submit(AgentRuntimeStoredEvent(
                            sessionID: session, eventID: "r\(runner):\(seq)", runnerID: "r\(runner)",
                            runnerSeq: seq, event: AgentEventsRPC.json(event)))
                    }
                }
            }
        }
        try await sink.flush(session: session)

        #expect(wire.pushedSeqs == Array(1...40))
        let prevs = wire.pushes.compactMap { $0.params["prev_session_seq"]?.intValue }
        #expect(prevs == Array(0...39))
        // Each commit acked its runners before its events were pushed.
        let entries = log.value
        #expect(!entries.isEmpty && entries.count % 2 == 0)
        for (index, entry) in entries.enumerated() {
            #expect(entry.hasPrefix(index % 2 == 0 ? "ack" : "publish"), "\(index): \(entry)")
        }
        #expect(try await temp.store.lastEventID(runnerID: "r2") == "r2:10")
        await temp.cleanUp()
    }

    @Test("a store that fails mid-batch: no push and no ack; the batch commits on retry, then acks and pushes")
    func failedCommitPushesNothing() async throws {
        let temp = try TempStore()
        let session = UUID()
        let hub = AgentEventHub(store: temp.store)
        let wire = Wire()
        await Self.subscribe(hub, wire, connection: UUID(), session: session)
        let failing = Box(true)
        let commits = Box<[AgentRuntimeCommit]>([])
        let sink = StoreAgentRuntimeEventSink(
            store: temp.store,
            limits: AgentEventBatcher.Limits(maxEvents: 3, maxHold: .seconds(60), retryDelay: .seconds(3_600)),
            append: { session, inputs in
                // The store itself rolls the batch back when an event in the
                // middle of it fails: here, one from a newer contract.
                var batch = inputs
                if failing.value { batch[1].event.v = AgentRuntimeProtocol.version + 1 }
                return try await temp.store.append(session: session, events: batch)
            },
            publish: { session, events in await hub.publish(session: session, events: events) })
        sink.setCommitHandler { commits.value.append($0) }

        func submit(_ seq: Int) async {
            await sink.submit(AgentRuntimeStoredEvent(
                sessionID: session, eventID: "r:\(seq)", runnerID: "r", runnerSeq: seq,
                event: AgentEventsRPC.json(Self.event(session, Self.notice("\(seq)")))))
        }
        for seq in 1...3 { await submit(seq) }
        #expect(commits.value.count == 1)
        #expect(commits.value.first?.error != nil)
        #expect(commits.value.first?.ackThrough.isEmpty == true)
        #expect(wire.pushes.isEmpty)
        #expect(try await temp.store.streamMarks(session: session).highWater == 0)
        await #expect(throws: AgentRuntimeEventSinkError.self) { try await sink.flush(session: session) }

        failing.value = false
        await submit(4)
        try await sink.flush(session: session)
        #expect(commits.value.last?.error == nil)
        #expect(commits.value.last?.ackThrough == ["r": 4])
        #expect(wire.pushedSeqs == [1, 2, 3, 4])
        await temp.cleanUp()
    }

    @Test("an event that doesn't decode is stored as a notice, so it is still acked")
    func undecodableEventBecomesNotice() async throws {
        let temp = try TempStore()
        let session = UUID()
        let commits = Box<[AgentRuntimeCommit]>([])
        let sink = StoreAgentRuntimeEventSink(store: temp.store, publish: { _, _ in })
        sink.setCommitHandler { commits.value.append($0) }
        try await sink.store(AgentRuntimeStoredEvent(
            sessionID: session, eventID: "r:1", runnerID: "r", runnerSeq: 1,
            event: .object(["type": .string("item.upserted"), "payload": .object([:])])))
        let page = try await temp.store.events(session: session)
        #expect(page.events.map(\.type) == [.notice])
        #expect(commits.value.last?.ackThrough == ["r": 1])
        await temp.cleanUp()
    }

    private func waitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }
}
