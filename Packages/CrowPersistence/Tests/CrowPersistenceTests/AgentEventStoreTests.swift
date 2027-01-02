import Foundation
import Testing
@testable import CrowCore
@testable import CrowPersistence

/// The SDK runtime's event store (CROW-1619). Every store here is in memory
/// or in a temporary directory, never the live data directory (ADR 0012).
@Suite struct AgentEventStoreTests {
    static let session = UUID(uuidString: "5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21")!

    // MARK: - Helpers

    /// #1613's golden fixtures, read in place from CrowCore's tests (the
    /// sidecar's tests read them by relative path the same way).
    static var fixtureDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime", isDirectory: true)
    }

    static let scenarios = [
        "text-only-turn", "thinking-and-bash", "edit-tool", "todo-list", "subagent",
        "approval-always-allow", "question-after-restart", "interrupted-turn",
        "usage-limit-failure", "image-message", "truncated-tool", "unknown-event",
        "imported-history", "background-tasks",
    ]

    /// A scenario's events as a producer emits them: no store sequences, and
    /// re-addressed to `session`.
    static func events(_ name: String, session: UUID = session) throws -> [AgentRuntimeEvent] {
        let data = try Data(contentsOf: fixtureDirectory.appendingPathComponent("\(name).json"))
        return try JSONDecoder().decode([AgentRuntimeEvent].self, from: data).map {
            var event = $0
            event.seq = nil
            event.sessionSeq = nil
            event.sessionID = session
            return event
        }
    }

    /// Inputs with ids the way #1618 makes them: `<runner_id>:<runner_seq>`
    /// for a runner's events (a new runner at each `runner_seq` 1), and a
    /// crowd id for events crowd writes itself.
    static func inputs(_ events: [AgentRuntimeEvent], prefix: String) -> [AgentEventInput] {
        var runner = 0
        return events.enumerated().map { index, event in
            guard let runnerSeq = event.runnerSeq else {
                return AgentEventInput(eventID: "crowd:\(prefix):\(index)", event: event)
            }
            if runnerSeq == 1 { runner += 1 }
            let runnerID = "\(prefix)-runner-\(runner)"
            return AgentEventInput(
                eventID: AgentEventInput.eventID(runnerID: runnerID, runnerSeq: runnerSeq),
                runnerID: runnerID, event: event)
        }
    }

    static func inputs(_ name: String, session: UUID = session) throws -> [AgentEventInput] {
        inputs(try events(name, session: session), prefix: "\(name)-\(session.uuidString.prefix(4))")
    }

    static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-event-store-\(UUID().uuidString)", isDirectory: true)
    }

    static func delta(_ session: UUID, _ text: String, item: String = "item:a", runnerSeq: Int64? = nil) -> AgentRuntimeEvent {
        AgentRuntimeEvent(
            sessionID: session, runnerSeq: runnerSeq, at: "2026-12-08T20:00:00.000Z",
            body: .itemDelta(AgentRuntimeItemDelta(itemID: item, turnID: "turn:t", stream: .text, text: text)))
    }

    /// A clock tests move by hand.
    final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date {
            lock.lock()
            defer { lock.unlock() }
            return current
        }
        func advance(_ seconds: TimeInterval) {
            lock.lock()
            current = current.addingTimeInterval(seconds)
            lock.unlock()
        }
    }

    // MARK: - Opening and migrations

    @Test func migratesAnEmptyFileAndSetsItsPragmas() async throws {
        let dir = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AgentEventStore(directory: dir)
        #expect(store.path == dir.appendingPathComponent("agent-runtime.sqlite").path)
        #expect(try await store.schemaVersion() == AgentEventStoreSchema.version)
        await store.close()

        let db = try SQLiteConnection(path: store.path)
        defer { db.close() }
        #expect(try db.first("PRAGMA user_version") { $0.int(0) } == 3)
        #expect(try db.first("PRAGMA journal_mode") { $0.text(0) } == "wal")
        #expect(try db.first("PRAGMA auto_vacuum") { $0.int(0) } == 2)  // incremental
        var tables: [String] = []
        try db.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'agent_%' ORDER BY name") {
            tables.append($0.text(0))
        }
        #expect(tables == [
            "agent_command_receipts", "agent_events", "agent_items", "agent_runner_cursors",
            "agent_runtime_requests", "agent_session_status", "agent_streams", "agent_tasks", "agent_turns",
        ])

        // Reopening runs nothing again and keeps the data.
        let reopened = try AgentEventStore(directory: dir)
        #expect(try await reopened.schemaVersion() == 3)
        await reopened.close()
    }

    /// A file from a build before tasks (crow#1695) gains the tasks table on
    /// open and keeps what it held.
    @Test func aVersionOneFileGainsTheTasksTable() async throws {
        let dir = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try SQLiteConnection(path: dir.appendingPathComponent(AgentEventStore.fileName).path)
        try db.transaction(immediate: true) {
            for statement in AgentEventStoreSchema.migrations[0] { try db.run(statement) }
            try db.run("PRAGMA user_version = 1")
        }
        try db.run("""
            INSERT INTO agent_streams (session_id, high_water, pruned_through, updated_at)
            VALUES ('\(Self.session.uuidString)', 7, 0, 0)
            """)
        db.close()

        let store = try AgentEventStore(directory: dir)
        #expect(try await store.schemaVersion() == AgentEventStoreSchema.version)
        #expect(try await store.streamMarks(session: Self.session).highWater == 7)
        #expect(try await store.tasks(session: Self.session, includeEnded: true).isEmpty)
        await store.close()
    }

    /// A file from a build before thread paging (crow#1732) gains the index
    /// one thread's page reads by, and keeps its items.
    @Test func aVersionTwoFileGainsTheThreadIndex() async throws {
        let dir = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try SQLiteConnection(path: dir.appendingPathComponent(AgentEventStore.fileName).path)
        try db.transaction(immediate: true) {
            for statement in AgentEventStoreSchema.migrations[0] + AgentEventStoreSchema.migrations[1] {
                try db.run(statement)
            }
            try db.run("PRAGMA user_version = 2")
        }
        db.close()

        let store = try AgentEventStore(directory: dir)
        try await store.append(session: Self.session, events: try Self.inputs("subagent"))
        #expect(try await store.schemaVersion() == 3)
        let indexes = try await Self.rawRows(store, """
            SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'agent_items' ORDER BY name
            """)
        #expect(indexes.contains(["agent_items_thread_ordinal"]))
        let plan = try await Self.rawRows(store, """
            EXPLAIN QUERY PLAN SELECT item_id FROM agent_items
            WHERE session_id = 'x' AND thread_id = 'main' AND ordinal < 9 ORDER BY ordinal DESC LIMIT 3
            """)
        #expect(plan.contains { $0.joined(separator: " ").contains("agent_items_thread_ordinal") },
                "a thread's page reads by the index: \(plan)")
        #expect(!(try await store.snapshot(session: Self.session).items.isEmpty))
        await store.close()
    }

    /// The file holds full tool inputs, so it and its `-wal` and `-shm` files
    /// are owner-only, like `store.json`, whatever the umask.
    @Test func theDatabaseFilesAreOwnerOnly() async throws {
        let dir = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        func mode(_ path: String) throws -> Int {
            try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
        }
        let store = try AgentEventStore(directory: dir)
        try await store.append(session: Self.session, events: [AgentEventInput(eventID: "e", event: Self.delta(Self.session, "x"))])
        for suffix in ["", "-wal", "-shm"] {
            #expect(try mode(store.path + suffix) == 0o600, "agent-runtime.sqlite\(suffix)")
        }
        #expect(try mode(dir.path) == 0o700)
        await store.close()

        // A file an earlier run left readable is narrowed when it opens.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.path)
        let reopened = try AgentEventStore(directory: dir)
        #expect(try mode(reopened.path) == 0o600)
        await reopened.close()
    }

    @Test func refusesASchemaNewerThanThisBuild() throws {
        let dir = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try SQLiteConnection(path: dir.appendingPathComponent(AgentEventStore.fileName).path)
        try db.run("PRAGMA user_version = 99")
        db.close()
        #expect(throws: AgentEventStoreError.newerSchema(found: 99, known: AgentEventStoreSchema.version)) {
            _ = try AgentEventStore(directory: dir)
        }
    }

    @Test func aClosedStoreRefusesAndEndsItsStreams() async throws {
        let store = try AgentEventStore.inMemory()
        let batches = await store.committedBatches()
        await store.close()
        var received = 0
        for await _ in batches { received += 1 }
        #expect(received == 0)
        await #expect(throws: AgentEventStoreError.closed) {
            try await store.append(session: Self.session, events: [])
        }
    }

    // MARK: - Deferred (crow#1677)

    @Test func aDeferredStoreReadsAsEmptyAndMakesNoFileUntilItsFirstWrite() async throws {
        let dir = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(AgentEventStore.fileName).path
        let store = AgentEventStore.deferred(directory: dir)
        #expect(store.path == file)
        #expect(await !store.isOpen)
        // Every read answers as the empty file would, and none makes it.
        let page = try await store.events(session: Self.session)
        #expect(page.events.isEmpty && page.highWater == 0)
        #expect(try await store.coldLoad() == AgentEventStoreColdState(rows: [], pendingRequests: [:]))
        #expect(try await store.pendingRequests(session: Self.session).isEmpty)
        #expect(try await store.receipt(commandID: "cmd") == nil)
        #expect(try await store.lastEventID(runnerID: "r") == nil)
        #expect(try await store.streamMarks(session: Self.session).highWater == 0)
        _ = try await store.prune(liveSessionIDs: [])
        try await store.deleteSession(Self.session)
        #expect(!FileManager.default.fileExists(atPath: dir.path))

        // A consumer that subscribed before the file opened sees what the
        // first write commits; that write makes the file.
        let batches = await store.committedBatches()
        let inputs = try Self.inputs("text-only-turn")
        try await store.append(session: Self.session, events: inputs)
        #expect(await store.isOpen)
        #expect(FileManager.default.fileExists(atPath: file))
        var iterator = batches.makeAsyncIterator()
        #expect(await iterator.next()?.events.count == inputs.count)
        await store.close()

        let reopened = try AgentEventStore(directory: dir)
        #expect(try await reopened.events(session: Self.session).events.count == inputs.count)
        await reopened.close()
    }

    @Test func aRejectionOpensADeferredStoresFile() async throws {
        let dir = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AgentEventStore.deferred(directory: dir)
        let command = AgentCommand(id: "cmd-bad", type: "respond", sessionID: Self.session)
        try await store.recordRejection(command: command, error: "no such request")
        #expect(await store.isOpen)
        #expect(try await store.receipt(commandID: "cmd-bad")?.status == .rejected)
        await store.close()
    }

    @Test func aDeferredStoreThatCantOpenStaysDeferredAndTriesAgain() async throws {
        let parent = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        // A file where the store's directory should be.
        let dir = parent.appendingPathComponent("data")
        try Data("not a directory".utf8).write(to: dir)
        let store = AgentEventStore.deferred(directory: dir)
        await #expect(throws: (any Error).self) { try await store.open() }
        await #expect(throws: (any Error).self) {
            try await store.append(session: Self.session, events: try Self.inputs("text-only-turn"))
        }
        #expect(await !store.isOpen)
        #expect(try await store.events(session: Self.session).events.isEmpty)

        try FileManager.default.removeItem(at: dir)
        try await store.open()
        try await store.open()
        #expect(await store.isOpen)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(AgentEventStore.fileName).path))
        await store.close()
    }

    @Test func aClosedDeferredStoreNeverOpens() async throws {
        let dir = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AgentEventStore.deferred(directory: dir)
        await store.close()
        await #expect(throws: AgentEventStoreError.closed) { try await store.open() }
        await #expect(throws: AgentEventStoreError.closed) {
            try await store.append(session: Self.session, events: [])
        }
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    // MARK: - Appending

    @Test func storesEveryScenarioAndReadsItBack() async throws {
        let store = try AgentEventStore.inMemory()
        for (offset, name) in Self.scenarios.enumerated() {
            let session = UUID()
            let inputs = try Self.inputs(name, session: session)
            let result = try await store.append(session: session, events: inputs)
            #expect(result.stored.count == inputs.count, "\(name)")
            #expect(result.stored.map(\.sessionSeq) == (1...Int64(inputs.count)).map { $0 })
            let page = try await store.events(session: session)
            #expect(page.highWater == Int64(inputs.count))
            #expect(!page.hasMore)
            // Each event reads back as it went in, plus its sequences.
            for (stored, input) in zip(page.events, inputs) {
                var expected = input.event
                expected.seq = stored.seq
                expected.sessionSeq = stored.sessionSeq
                #expect(stored == expected, "\(name) #\(offset)")
            }
            #expect(page.events.map(\.seq) == result.stored.map(\.event.seq))
        }
    }

    @Test func sessionSeqIsDensePerSessionAndSeqIsGlobal() async throws {
        let store = try AgentEventStore.inMemory()
        let a = UUID()
        let b = UUID()
        var seqs: [Int64] = []
        for round in 0..<3 {
            for session in [a, b, a] {
                let result = try await store.append(session: session, events: [
                    AgentEventInput(eventID: "e-\(session)-\(round)-\(seqs.count)", event: Self.delta(session, "x")),
                ])
                seqs.append(try #require(result.stored.first?.event.seq))
            }
        }
        #expect(seqs == seqs.sorted())
        #expect(Set(seqs).count == seqs.count)
        let pageA = try await store.events(session: a)
        let pageB = try await store.events(session: b)
        #expect(pageA.events.map(\.sessionSeq) == (1...6).map { Int64($0) })
        #expect(pageB.events.map(\.sessionSeq) == (1...3).map { Int64($0) })
        #expect(try await store.streamMarks(session: a).highWater == 6)
    }

    @Test func aResentEventIsSkipped() async throws {
        let store = try AgentEventStore.inMemory()
        let inputs = try Self.inputs("text-only-turn")
        try await store.append(session: Self.session, events: Array(inputs.prefix(5)))
        // A reconnecting runner resends from 3: only 6… are new.
        let result = try await store.append(session: Self.session, events: Array(inputs[2...]))
        #expect(result.duplicateEventIDs == inputs[2..<5].map(\.eventID))
        #expect(result.stored.map(\.eventID) == inputs[5...].map(\.eventID))
        #expect(result.stored.map(\.sessionSeq) == [6, 7, 8, 9])
        #expect(result.acknowledgedEventIDs.count == inputs.count - 2)
        // The same id twice in one batch is stored once.
        let twice = try await store.append(session: Self.session, events: [
            AgentEventInput(eventID: "crowd:x", event: Self.delta(Self.session, "a")),
            AgentEventInput(eventID: "crowd:x", event: Self.delta(Self.session, "a")),
        ])
        #expect(twice.stored.count == 1)
        #expect(twice.duplicateEventIDs == ["crowd:x"])
    }

    @Test func aRunnerEventOlderThanItsNewestStoredIsSkippedAndNamed() async throws {
        let store = try AgentEventStore.inMemory()
        func input(_ seq: Int64) -> AgentEventInput {
            AgentEventInput(
                eventID: AgentEventInput.eventID(runnerID: "r1", runnerSeq: seq), runnerID: "r1",
                event: Self.delta(Self.session, "\(seq)", runnerSeq: seq))
        }
        #expect(try await store.lastEventID(runnerID: "r1") == nil)
        // 2 was dropped as superseded before the commit; 3 was stored.
        try await store.append(session: Self.session, events: [input(1), input(3)])
        #expect(try await store.lastEventID(runnerID: "r1") == "r1:3")
        // A resend of 2 must not land on top of 3's newer state.
        let resend = try await store.append(session: Self.session, events: [input(2), input(3), input(4)])
        #expect(resend.duplicateEventIDs == ["r1:2", "r1:3"])
        #expect(resend.stored.map(\.eventID) == ["r1:4"])
        #expect(try await store.lastEventID(runnerID: "r1") == "r1:4")
    }

    @Test func aCommandIsAppliedOnceAndARetryGetsTheEarlierResult() async throws {
        let store = try AgentEventStore.inMemory()
        let command = AgentCommand(id: "cmd-1", type: "send", sessionID: Self.session)
        let inputs = try Self.inputs("text-only-turn")
        let first = try await store.append(session: Self.session, events: Array(inputs.prefix(3)), command: command)
        #expect(first.resultSessionSeq == 3)
        #expect(first.stored.allSatisfy { $0.commandID == "cmd-1" })
        try await store.append(session: Self.session, events: Array(inputs[3...]))

        let retry = try await store.append(session: Self.session, events: Array(inputs.prefix(3)), command: command)
        #expect(retry.stored.isEmpty)
        #expect(retry.replayedReceipt?.commandID == "cmd-1")
        #expect(retry.resultSessionSeq == 3)
        #expect(retry.highWater == Int64(inputs.count))

        let receipt = try #require(try await store.receipt(commandID: "cmd-1"))
        #expect(receipt.status == .accepted)
        #expect(receipt.commandType == "send")
        #expect(receipt.resultSessionSeq == 3)
        #expect(try await store.receipt(commandID: "missing") == nil)
        // The command's events name it in the log.
        #expect(try await Self.rawRows(store, "SELECT DISTINCT command_id FROM agent_events WHERE command_id IS NOT NULL")
            == [["cmd-1"]])
    }

    @Test func aRejectedCommandKeepsFailing() async throws {
        let store = try AgentEventStore.inMemory()
        let command = AgentCommand(id: "cmd-bad", type: "respond", sessionID: Self.session)
        let receipt = try await store.recordRejection(command: command, error: "request already resolved")
        #expect(receipt.status == .rejected)
        for _ in 0..<2 {
            await #expect(throws: AgentEventStoreError.commandRejected(
                commandID: "cmd-bad", error: "request already resolved")) {
                try await store.append(
                    session: Self.session, events: [AgentEventInput(eventID: "e", event: Self.delta(Self.session, "x"))],
                    command: command)
            }
        }
        #expect(try await store.events(session: Self.session).events.isEmpty)
        // A rejection never overwrites an accepted receipt.
        let accepted = AgentCommand(id: "cmd-ok", type: "send", sessionID: Self.session)
        try await store.append(session: Self.session, events: [], command: accepted)
        #expect(try await store.recordRejection(command: accepted, error: "late").status == .accepted)
    }

    /// A command id names one command of one session. Another session reusing
    /// it is refused, not handed the first session's result or error.
    @Test func aCommandIDOfAnotherSessionIsRefused() async throws {
        let store = try AgentEventStore.inMemory()
        let other = UUID()
        try await store.append(
            session: Self.session, events: [AgentEventInput(eventID: "e1", event: Self.delta(Self.session, "x"))],
            command: AgentCommand(id: "cmd-shared", type: "send", sessionID: Self.session))
        let reused = AgentCommand(id: "cmd-shared", type: "send", sessionID: other)
        await #expect(throws: AgentEventStoreError.commandSessionMismatch(commandID: "cmd-shared")) {
            try await store.append(
                session: other, events: [AgentEventInput(eventID: "e2", event: Self.delta(other, "y"))],
                command: reused)
        }
        await #expect(throws: AgentEventStoreError.commandSessionMismatch(commandID: "cmd-shared")) {
            try await store.recordRejection(command: reused, error: "no")
        }
        #expect(try await store.events(session: other).events.isEmpty)
        #expect(try await store.receipt(commandID: "cmd-shared")?.sessionID == Self.session)

        // The same holds for a rejected command's id.
        try await store.recordRejection(
            command: AgentCommand(id: "cmd-no", type: "respond", sessionID: Self.session), error: "gone")
        await #expect(throws: AgentEventStoreError.commandSessionMismatch(commandID: "cmd-no")) {
            try await store.append(
                session: other, events: [], command: AgentCommand(id: "cmd-no", type: "respond", sessionID: other))
        }
    }

    @Test func aFailingEventRollsBackTheWholeBatch() async throws {
        let store = try AgentEventStore.inMemory()
        let batches = await store.committedBatches()
        let inputs = try Self.inputs("approval-always-allow")
        try await store.append(session: Self.session, events: Array(inputs.prefix(3)))
        let before = try await store.snapshot(session: Self.session)

        let stray = AgentEventInput(eventID: "crowd:stray", event: Self.delta(UUID(), "not this session"))
        let command = AgentCommand(id: "cmd-roll", type: "send", sessionID: Self.session)
        await #expect(throws: AgentEventStoreError.self) {
            try await store.append(
                session: Self.session, events: Array(inputs[3..<6]) + [stray], command: command)
        }
        // Nothing of it stayed: no events, no receipt, no projection change.
        #expect(try await store.streamMarks(session: Self.session).highWater == 3)
        #expect(try await store.events(session: Self.session).events.count == 3)
        #expect(try await store.receipt(commandID: "cmd-roll") == nil)
        #expect(try await store.snapshot(session: Self.session) == before)
        #expect(try await store.pendingRequests(session: Self.session).isEmpty)

        // A newer contract version fails the batch the same way.
        var newer = inputs[3]
        newer.event.v = AgentRuntimeProtocol.version + 1
        await #expect(throws: AgentEventStoreError.newerContractVersion(
            eventID: newer.eventID, version: AgentRuntimeProtocol.version + 1)) {
            try await store.append(session: Self.session, events: [newer])
        }

        // Only the first, committed batch was published.
        await store.close()
        var published: [AgentCommittedBatch] = []
        for await batch in batches { published.append(batch) }
        #expect(published.count == 1)
        #expect(published.first?.events.map(\.sessionSeq) == [1, 2, 3])
    }

    @Test func committedBatchesReachEveryConsumerInOrder() async throws {
        let store = try AgentEventStore.inMemory()
        let first = await store.committedBatches()
        let second = await store.committedBatches()
        let inputs = try Self.inputs("approval-always-allow")
        try await store.append(session: Self.session, events: Array(inputs.prefix(4)))
        try await store.append(session: Self.session, events: Array(inputs[4..<5]),
                               command: AgentCommand(id: "c", type: "send", sessionID: Self.session))
        // A batch of nothing but duplicates stores nothing and publishes nothing.
        try await store.append(session: Self.session, events: Array(inputs.prefix(2)))
        await store.close()

        for stream in [first, second] {
            var batches: [AgentCommittedBatch] = []
            for await batch in stream { batches.append(batch) }
            #expect(batches.map { $0.events.map(\.sessionSeq) } == [[1, 2, 3, 4], [5]])
            #expect(batches.last?.commandID == "c")
            #expect(batches.last?.highWater == 5)
            #expect(batches.last?.status.runStatus == .waiting)
            #expect(batches.last?.status.pendingRequest?.requestID == "request:claude:toolu_01ApproveGit1")
        }
    }

    /// A consumer that stalls keeps only the newest batches; it finds the
    /// gap by `session_seq` and reads what it missed from the store.
    @Test func aStalledConsumerKeepsTheNewestBatchesAndReadsTheRestBack() async throws {
        let store = try AgentEventStore.inMemory()
        let batches = await store.committedBatches(bufferingNewest: 2)
        for index in 1...4 {
            try await store.append(
                session: Self.session,
                events: [AgentEventInput(eventID: "e\(index)", event: Self.delta(Self.session, "\(index)"))])
        }
        // What the stream will drop is still in the store.
        let missed = try await store.events(session: Self.session, after: 0, limit: 2)
        #expect(missed.events.map(\.sessionSeq) == [1, 2])
        await store.close()
        var received: [[Int64?]] = []
        for await batch in batches { received.append(batch.events.map(\.sessionSeq)) }
        #expect(received == [[3], [4]])
    }

    // MARK: - Projections

    /// The store loads only the rows a batch needs, so replaying through it in
    /// batches of any size must give what the pure reducer gives: the stored
    /// status row after every batch, and every row at the end. All scenarios
    /// run as one session, so later turns meet the rows earlier turns left
    /// (a task list still running, items of an interrupted turn).
    @Test(arguments: [1, 2, 3, 5, 1_000])
    func projectionsMatchThePureReducerInBatchesOf(_ size: Int) async throws {
        let store = try AgentEventStore.inMemory()
        let session = UUID()
        var events: [AgentRuntimeEvent] = []
        for name in Self.scenarios { events += try Self.events(name, session: session) }
        let inputs = Self.inputs(events, prefix: "all")
        var expected = AgentProjectionState(sessionID: session)
        var start = 0
        while start < inputs.count {
            let batch = Array(inputs[start..<min(start + size, inputs.count)])
            try await store.append(session: session, events: batch)
            AgentProjection.apply(batch.map(\.event), to: &expected)
            let stored = try await store.statusRows().first { $0.status.sessionID == session }
            #expect(stored?.status == expected.status, "after event \(start + batch.count) of \(inputs.count)")
            start += size
        }

        let snapshot = try await store.snapshot(session: session, thread: nil, itemLimit: 10_000)
        #expect(snapshot.status == expected.status)
        #expect(snapshot.items == expected.orderedItems)
        #expect(snapshot.turns == expected.turns.values.sorted { $0.ordinal < $1.ordinal })
        #expect(snapshot.openRequests == expected.pendingRequests)
        #expect(try await store.tasks(session: session, includeEnded: true)
            == AgentProjection.ordered(Array(expected.tasks.values)).map(\.task))
        #expect(snapshot.snapshotSessionSeq == Int64(inputs.count))
        #expect(!snapshot.hasMoreBefore)
    }

    /// A task list stays `running` after its turn ends. The next turn's status
    /// row must not depend on whether that list was in the batch.
    @Test(arguments: [1, 1_000])
    func anEarlierTurnsTaskListLeavesTheNextTurnsStatusAlone(_ size: Int) async throws {
        let store = try AgentEventStore.inMemory()
        let at = "2026-12-08T20:00:00.000Z"
        let secondTurn: [AgentRuntimeEvent] = [
            .itemUpserted(AgentRuntimeItem(
                itemID: "item:user2", turnID: "turn:2", kind: .userMessage, status: .completed, text: "Thanks")),
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:2", status: .running, userItemID: "item:user2")),
            .itemUpserted(AgentRuntimeItem(
                itemID: "item:think2", turnID: "turn:2", kind: .reasoning, status: .completed, text: "Done")),
        ].map { AgentRuntimeEvent(sessionID: Self.session, at: at, body: $0) }
        let events = try Self.events("todo-list") + secondTurn
        let inputs = Self.inputs(events, prefix: "todo")
        var start = 0
        while start < inputs.count {
            try await store.append(session: Self.session, events: Array(inputs[start..<min(start + size, inputs.count)]))
            start += size
        }
        var expected = AgentProjectionState(sessionID: Self.session)
        AgentProjection.apply(events, to: &expected)
        let stored = try #require(try await store.statusRows().first)
        #expect(stored.status == expected.status)
        #expect(stored.status.doingNow == "Working")
    }

    @Test func midTurnProjectionsAreQueryable() async throws {
        let store = try AgentEventStore.inMemory()
        let inputs = try Self.inputs("approval-always-allow")
        try await store.append(session: Self.session, events: Array(inputs.prefix(5)))

        let pending = try await store.pendingRequests(session: Self.session)
        #expect(pending.map(\.requestID) == ["request:claude:toolu_01ApproveGit1"])

        let db = try await Self.rawRows(store, """
            SELECT kind, status, response_capability, item_id FROM agent_runtime_requests
            """)
        #expect(db == [["command", "pending", "live", "item:claude:toolu_01ApproveGit1"]])
        let items = try await Self.rawRows(store, """
            SELECT item_id, thread_id, kind, status, ordinal FROM agent_items ORDER BY ordinal
            """)
        #expect(items == [
            ["item:claude:0a1b2c3d-5555-4a6b-8c7d-000000000006", "main", "user_message", "completed", "1"],
            ["item:claude:toolu_01ApproveGit1", "main", "tool_call", "waiting", "2"],
        ])
        let status = try await Self.rawRows(store, "SELECT run_status, active_turn_id FROM agent_session_status")
        #expect(status == [["waiting", "turn:claude:0a1b2c3d-5555-4a6b-8c7d-000000000006"]])
    }

    /// crow#1818: crowd reads back the scheduling calls a runner made before
    /// a restart, oldest first, and only those tools'.
    @Test func toolCallsReadsTheNamedToolsCallsInOrder() async throws {
        let store = try AgentEventStore.inMemory()
        let at = "2026-12-08T20:00:00.000Z"
        func call(_ id: String, _ tool: String, _ output: String) -> AgentRuntimeEventBody {
            .itemUpserted(AgentRuntimeItem(
                itemID: id, turnID: "turn:1", kind: .toolCall, status: .completed, completedAt: at,
                toolName: tool, input: .object(["cron": .string("0 * * * *")]), outputText: output))
        }
        let events: [AgentRuntimeEvent] = [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            call("item:cron", "CronCreate", "Scheduled recurring job aaaa1111"),
            call("item:bash", "Bash", "ok"),
            call("item:wake", "ScheduleWakeup", "(in 600s)"),
            .itemUpserted(AgentRuntimeItem(
                itemID: "item:text", turnID: "turn:1", kind: .assistantMessage, status: .completed, text: "CronCreate")),
        ].map { AgentRuntimeEvent(sessionID: Self.session, at: at, body: $0) }
        try await store.append(session: Self.session, events: Self.inputs(events, prefix: "sched"))

        let calls = try await store.toolCalls(session: Self.session, named: ["ScheduleWakeup", "CronCreate", "CronDelete"])
        #expect(calls.map(\.itemID) == ["item:cron", "item:wake"])
        #expect(calls.first?.outputText == "Scheduled recurring job aaaa1111")
        #expect(calls.first?.input?["cron"]?.stringValue == "0 * * * *")
        #expect(try await store.toolCalls(session: UUID(), named: ["CronCreate"]).isEmpty)
        #expect(try await store.toolCalls(session: Self.session, named: []).isEmpty)
    }

    /// Restart recovery's read (#1625): status, newest turns first, the latest
    /// turn's requests whatever their status, and the active turn's open items.
    @Test func theRecoveryViewShowsWhatADeadRunnerLeftOpen() async throws {
        let store = try AgentEventStore.inMemory()
        #expect(try await store.recoveryView(session: Self.session) == AgentRecoveryView(sessionID: Self.session))

        let inputs = try Self.inputs("approval-always-allow")
        try await store.append(session: Self.session, events: Array(inputs.prefix(5)))
        let turn = "turn:claude:0a1b2c3d-5555-4a6b-8c7d-000000000006"
        let view = try await store.recoveryView(session: Self.session)
        #expect(view.status?.activeTurnID == turn)
        #expect(view.latestTurn?.turnID == turn)
        #expect(view.pendingRequests.map(\.requestID) == ["request:claude:toolu_01ApproveGit1"])
        #expect(view.latestTurnRequests.map(\.requestID) == ["request:claude:toolu_01ApproveGit1"])
        // The completed user message isn't open; the tool call waiting on approval is.
        #expect(view.openItems.map(\.item.itemID) == ["item:claude:toolu_01ApproveGit1"])

        // Once the turn ends nothing is open, and its resolved request is still listed.
        try await store.append(session: Self.session, events: Array(inputs.dropFirst(5)))
        let done = try await store.recoveryView(session: Self.session)
        #expect(done.status?.activeTurnID == nil)
        #expect(done.openItems.isEmpty)
        #expect(done.pendingRequests.isEmpty)
        #expect(done.latestTurnRequests.map(\.status) == [.resolved])
        #expect(try await store.recoveryView(session: Self.session, turnLimit: 1).recentTurns.count == 1)
    }

    /// Tasks outlive their turns (crow#1695): the live ones are kept and read
    /// back across batches, and a runner's end ends them even in a batch
    /// that names none of them.
    @Test func liveTasksOutliveTheirTurnsAndEndWithTheirRunner() async throws {
        let store = try AgentEventStore.inMemory()
        let inputs = try Self.inputs("background-tasks")
        // The launching turn is over; its three tasks and an ambient one run on.
        try await store.append(session: Self.session, events: Array(inputs.prefix(16)))
        let live = try await store.tasks(session: Self.session)
        #expect(live.map(\.taskID) == ["bnteuyrlu", "bqx595gla", "a7d6c3dd1a28e6929", "w0live"])
        #expect(live.map(\.kind) == [.shell, .monitor, .subagent, .monitor])
        #expect(live.filter(\.isActivity).count == 3)
        #expect(try await store.statusRows().first?.status.activeTurnID == nil)
        let rows = try await Self.rawRows(store, """
            SELECT task_id, kind, status, item_id FROM agent_tasks WHERE task_id = 'bnteuyrlu'
            """)
        #expect(rows == [["bnteuyrlu", "shell", "running", "item:claude:toolu_01BgParity1"]])

        // One at a time: each batch names one task, and the rest stay as they were.
        for input in inputs[16..<20] { try await store.append(session: Self.session, events: [input]) }
        #expect(try await store.tasks(session: Self.session).map(\.taskID) == ["bnteuyrlu", "bqx595gla", "w0live"])
        #expect(try await store.tasks(session: Self.session, includeEnded: true).count == 4)

        // The runner dies: what it ran ends with it.
        let ended = AgentEventInput(eventID: "crowd:ended", event: AgentRuntimeEvent(
            sessionID: Self.session, at: "2026-12-08T19:25:00.000Z",
            body: .sessionEnded(AgentRuntimeSessionEnded(reason: .crashed, exitCode: 1))))
        try await store.append(session: Self.session, events: [ended])
        #expect(try await store.tasks(session: Self.session).isEmpty)
        let all = try await store.tasks(session: Self.session, includeEnded: true)
        #expect(all.map(\.status) == [.interrupted, .interrupted, .completed, .interrupted])
        #expect(all.first?.endedAt == "2026-12-08T19:25:00.000Z")
        // So do the calls that launched them, though that batch named none of them.
        let calls = try await Self.rawRows(store, """
            SELECT item_id, status FROM agent_items WHERE item_id IN
                ('item:claude:toolu_01BgParity1', 'item:claude:toolu_01BgMonitor1', 'item:claude:toolu_01BgSurvey1')
            ORDER BY item_id
            """)
        #expect(calls == [
            ["item:claude:toolu_01BgMonitor1", "interrupted"],
            ["item:claude:toolu_01BgParity1", "interrupted"],
            ["item:claude:toolu_01BgSurvey1", "completed"],
        ])
        // As the reducer has it with every event in memory.
        var expected = AgentProjectionState(sessionID: Self.session)
        AgentProjection.apply(Array(inputs[..<20]).map(\.event) + [ended.event], to: &expected)
        let snapshot = try await store.snapshot(session: Self.session, thread: nil, itemLimit: 1_000)
        #expect(snapshot.items == expected.orderedItems)
        #expect(snapshot.status == expected.status)
    }

    /// Reads the store's own connection for a raw query, values as text.
    static func rawRows(_ store: AgentEventStore, _ sql: String) async throws -> [[String]] {
        try await store.rawRowsForTests(sql)
    }

    // MARK: - Reads

    @Test func eventPagesHonorLimitAndBytesButAlwaysMoveOn() async throws {
        let store = try AgentEventStore.inMemory()
        let inputs = (1...10).map {
            AgentEventInput(eventID: "e\($0)", event: Self.delta(Self.session, String(repeating: "x", count: 100)))
        }
        try await store.append(session: Self.session, events: inputs)
        let limited = try await store.events(session: Self.session, after: 2, limit: 3)
        #expect(limited.events.map(\.sessionSeq) == [3, 4, 5])
        #expect(limited.hasMore)
        let tight = try await store.events(session: Self.session, after: 0, maxBytes: 250)
        #expect(tight.events.count == 1)  // two would pass 250 bytes
        #expect(tight.hasMore)
        let tiny = try await store.events(session: Self.session, after: 9, maxBytes: 1)
        #expect(tiny.events.map(\.sessionSeq) == [10])  // never an empty page while events remain
        #expect(!tiny.hasMore)
        let caughtUp = try await store.events(session: Self.session, after: 10)
        #expect(caughtUp.events.isEmpty)
        #expect(caughtUp.highWater == 10)
        #expect(!caughtUp.snapshotRequired)
    }

    @Test func snapshotsPageOlderItemsAndReadTheirMarkWithThem() async throws {
        let store = try AgentEventStore.inMemory()
        try await store.append(session: Self.session, events: try Self.inputs("thinking-and-bash"))
        let newest = try await store.snapshot(session: Self.session, itemLimit: 4)
        #expect(newest.items.map(\.ordinal) == [3, 4, 5, 6])
        #expect(newest.hasMoreBefore)
        #expect(newest.snapshotSessionSeq == 16)
        #expect(newest.status?.runStatus == .completed)
        #expect(newest.turns.map(\.turnID) == ["turn:claude:0a1b2c3d-1111-4a6b-8c7d-000000000002"])

        let older = try await store.snapshot(session: Self.session, itemLimit: 4, beforeOrdinal: 3)
        #expect(older.items.map(\.ordinal) == [1, 2])
        #expect(!older.hasMoreBefore)

        let small = try await store.snapshot(session: Self.session, maxBytes: 1)
        #expect(small.items.map(\.ordinal) == [6])
        #expect(small.hasMoreBefore)

        let empty = try await store.snapshot(session: UUID())
        #expect(empty.status == nil)
        #expect(empty.items.isEmpty)
        #expect(empty.snapshotSessionSeq == 0)
    }

    /// A long session that ran subagents: a prompt, a reply and a task tool
    /// call in the main conversation, `subagentItems` items in the subagent's
    /// thread, then the main conversation's last reply.
    static func subagentHeavy(_ session: UUID, subagentItems: Int) -> [AgentEventInput] {
        let at = "2026-12-11T18:00:00.000Z"
        let turn = "turn:main"
        func item(_ id: String, parent: String? = nil, _ kind: AgentItemKind, _ text: String? = nil) -> AgentRuntimeEvent {
            AgentRuntimeEvent(sessionID: session, at: at, body: .itemUpserted(AgentRuntimeItem(
                itemID: id, turnID: turn, parentItemID: parent, kind: kind, status: .completed, text: text,
                toolName: kind == .toolCall ? "Task" : nil, toolKind: kind == .toolCall ? .task : nil)))
        }
        var events = [
            item("prompt:context", .userMessage, "Workspace context"),
            AgentRuntimeEvent(sessionID: session, at: at, body: .turnStarted(
                AgentRuntimeTurnStarted(turnID: turn, status: .running, userItemID: "prompt:context"))),
            item("prompt:release", .userMessage, "/crow-release corveil"),
            item("reply:first", .assistantMessage, "Starting the review."),
            item("task", .toolCall),
        ]
        for index in 1...subagentItems {
            events.append(item("sub:\(index)", parent: "task", .assistantMessage, "Studying \(index)"))
        }
        events.append(item("reply:last", .assistantMessage, "Ready for release."))
        return events.enumerated().map { AgentEventInput(eventID: "crowd:heavy:\($0.offset)", event: $0.element) }
    }

    /// crow#1732: a subagent's items don't count against the main
    /// conversation's page, so a fresh view still starts at the first prompt.
    @Test func aSubagentsItemsNeverCrowdTheMainConversationOutOfItsPage() async throws {
        let store = try AgentEventStore.inMemory()
        try await store.append(session: Self.session, events: Self.subagentHeavy(Self.session, subagentItems: 300))

        // Every thread's newest 200: the subagent's items fill it, and the
        // main conversation's opening is cut off. The bug, kept for contrast.
        let mixed = try await store.snapshot(session: Self.session, thread: nil, itemLimit: 200)
        #expect(!mixed.items.contains { $0.item.itemID == "prompt:context" })
        #expect(mixed.hasMoreBefore)
        #expect(mixed.threadID == nil)

        let main = try await store.snapshot(session: Self.session, itemLimit: 200)
        #expect(main.threadID == AgentProjection.mainThreadID)
        #expect(main.items.map(\.item.itemID)
            == ["prompt:context", "prompt:release", "reply:first", "task", "reply:last"])
        #expect(main.items.allSatisfy { $0.threadID == AgentProjection.mainThreadID })
        #expect(!main.hasMoreBefore, "the whole main conversation fits")
        #expect(main.turns.map(\.turnID) == ["turn:main"])
        // Its byte budget is the main conversation's too.
        let tight = try await store.snapshot(session: Self.session, itemLimit: 2)
        #expect(tight.items.map(\.item.itemID) == ["task", "reply:last"])
        #expect(tight.hasMoreBefore)
        let rest = try await store.snapshot(session: Self.session, itemLimit: 200, beforeOrdinal: tight.items[0].ordinal)
        #expect(rest.items.map(\.item.itemID) == ["prompt:context", "prompt:release", "reply:first"])
        #expect(!rest.hasMoreBefore)
    }

    /// Turns, each a prompt and a reply: `(status, usage, cost, imported)`
    /// as the turn's `turn.completed` reports them, or no usage for a turn
    /// still running.
    static func usageTurns(
        _ session: UUID, _ turns: [(AgentRunStatus, (Int, Int)?, Double?, Bool)]
    ) -> [AgentEventInput] {
        let at = "2026-12-22T18:00:00.000Z"
        var events: [AgentRuntimeEvent] = []
        for (index, turn) in turns.enumerated() {
            let id = "turn:\(index + 1)"
            let imported: Bool? = turn.3 ? true : nil
            events.append(AgentRuntimeEvent(sessionID: session, at: at, body: .turnStarted(
                AgentRuntimeTurnStarted(turnID: id, status: .running, userItemID: "user:\(index + 1)", imported: imported))))
            for (item, kind) in [("user", AgentItemKind.userMessage), ("reply", .assistantMessage)] {
                events.append(AgentRuntimeEvent(sessionID: session, at: at, body: .itemUpserted(AgentRuntimeItem(
                    itemID: "\(item):\(index + 1)", turnID: id, kind: kind, status: .completed, text: item))))
            }
            guard let usage = turn.1 else { continue }
            events.append(AgentRuntimeEvent(sessionID: session, at: at, body: .turnCompleted(AgentRuntimeTurnCompleted(
                turnID: id, status: turn.0, usage: AgentRuntimeTurnUsage(totalInputTokens: usage.0, outputTokens: usage.1),
                durationMs: 1_000, costUSD: turn.2, imported: imported))))
        }
        return events.enumerated().map { AgentEventInput(eventID: "crowd:usage:\($0.offset)", event: $0.element) }
    }

    /// crow#1873: the newest page carries the tokens every turn used, not
    /// just the page's turns, so the SDK view's header shows the session's
    /// tokens whatever page is loaded. An older page leaves it out.
    @Test func theNewestPageCarriesEveryTurnsTokens() async throws {
        let store = try AgentEventStore.inMemory()
        try await store.append(session: Self.session, events: Self.usageTurns(Self.session, [
            (.completed, (1_000, 100), 0.02, false),
            (.completed, (2_000, 200), nil, false),
            (.completed, (3_000, 300), nil, false),
        ]))
        let newest = try await store.snapshot(session: Self.session, itemLimit: 2)
        #expect(newest.hasMoreBefore)
        #expect(newest.turns.map(\.turnID) == ["turn:3"])
        #expect(newest.totalTokens == 6_600)
        let older = try await store.snapshot(session: Self.session, itemLimit: 2, beforeOrdinal: newest.items[0].ordinal)
        #expect(older.totalTokens == nil)
        // A page of every thread carries it too: turns are the session's.
        #expect(try await store.snapshot(session: Self.session, thread: nil, itemLimit: 1).totalTokens == 6_600)
    }

    /// crow#1873: every turn counts, however it ended or wherever it came
    /// from; a turn still running has reported nothing yet.
    @Test func everyTurnCountsTowardTheTokens() async throws {
        let store = try AgentEventStore.inMemory()
        try await store.append(session: Self.session, events: Self.usageTurns(Self.session, [
            (.completed, (1_000, 100), nil, true),
            (.interrupted, (2_000, 200), nil, false),
            (.failed, (3_000, 300), nil, false),
            (.running, nil, nil, false),
        ]))
        #expect(try await store.snapshot(session: Self.session).totalTokens == 6_600)
        #expect(try await store.snapshot(session: UUID()).totalTokens == 0)
    }

    /// crow#1873: a change to several files is one call per file, and a
    /// request about it names the first file's call (Codex). The newest page
    /// carries every file's call with it, wherever they sit, so the approval
    /// shows each file it covers; not the next change's files, nor a file of
    /// another turn.
    @Test func aRequestAboutAChangeCarriesEveryFileOfIt() async throws {
        let store = try AgentEventStore.inMemory()
        let at = "2026-12-22T18:00:00.000Z"
        let base = AgentRuntimeID.Codex.item(threadID: "th", itemID: "call_patch")
        func file(_ index: Int, turn: String = "turn:codex:t1", path: String) -> AgentRuntimeEvent {
            AgentRuntimeEvent(sessionID: Self.session, at: at, body: .itemUpserted(AgentRuntimeItem(
                itemID: AgentRuntimeID.file(base, index: index), turnID: turn, kind: .toolCall, status: .waiting,
                toolName: "apply_patch", toolKind: .fileChange,
                input: .object(["file_path": .string(path), "kind": .string("update")]))))
        }
        let request = AgentRuntimeRequest(
            requestID: AgentRuntimeID.Codex.request(threadID: "th", itemID: "call_patch"), itemID: base,
            turnID: "turn:codex:t1", kind: .fileChange, status: .pending,
            responseCapability: .live(supportsFeedback: true), createdAt: at, toolName: "apply_patch")
        var events = [
            AgentRuntimeEvent(sessionID: Self.session, at: at, body: .turnStarted(
                AgentRuntimeTurnStarted(turnID: "turn:codex:t1", status: .running))),
            file(0, path: "/w/NOTES.old"), file(1, path: "/w/src/routes.ts"), file(2, path: "/w/src/slug.ts"),
            // A fourth file's id in another turn isn't this change's.
            file(3, turn: "turn:codex:t2", path: "/w/elsewhere.ts"),
            AgentRuntimeEvent(sessionID: Self.session, at: at, body: .requestOpened(request)),
        ]
        events += (1...3).map { n in
            AgentRuntimeEvent(sessionID: Self.session, at: at, body: .itemUpserted(AgentRuntimeItem(
                itemID: "reply:\(n)", turnID: "turn:codex:t1", kind: .assistantMessage, status: .completed, text: "\(n)")))
        }
        try await store.append(session: Self.session, events: Self.inputs(events, prefix: "patch"))
        let newest = try await store.snapshot(session: Self.session, itemLimit: 1)
        #expect(newest.requestItems.map(\.item.itemID) == [base, "\(base)#1", "\(base)#2"])
    }

    /// crow#1732: a subagent's thread pages back on its own, newest first,
    /// until its start.
    @Test func aSubagentsThreadPagesBackUntilItsStart() async throws {
        let store = try AgentEventStore.inMemory()
        try await store.append(session: Self.session, events: Self.subagentHeavy(Self.session, subagentItems: 130))
        var seen: [String] = []
        var before: Int64?
        var pages = 0
        repeat {
            let page = try await store.snapshot(session: Self.session, thread: "task", itemLimit: 50, beforeOrdinal: before)
            #expect(page.threadID == "task")
            #expect(page.items.allSatisfy { $0.threadID == "task" && $0.item.parentItemID == "task" })
            #expect(page.taskList == nil, "the task list is the main conversation's")
            #expect(!page.items.isEmpty)
            seen = page.items.map(\.item.itemID) + seen
            pages += 1
            before = page.hasMoreBefore ? page.items.first?.ordinal : nil
        } while before != nil && pages < 10
        #expect(pages == 3)
        #expect(seen == (1...130).map { "sub:\($0)" })
        // A thread with no items, or one the session doesn't have, is an empty last page.
        let none = try await store.snapshot(session: Self.session, thread: "no-such-call")
        #expect(none.items.isEmpty)
        #expect(!none.hasMoreBefore)
    }

    /// crow#1732: a subagent's request asks about a call in its thread, never
    /// in the main conversation's page. The newest page carries that call
    /// and the calls above it, wherever they sit, so a reader shows the
    /// command and the subagent that asks.
    @Test func theNewestPageCarriesEachOpenRequestsCallAndTheCallsAboveIt() async throws {
        let store = try AgentEventStore.inMemory()
        let at = "2026-12-11T18:00:00.000Z"
        func item(_ id: String, parent: String? = nil, _ kind: AgentItemKind, tool: String? = nil, _ text: String? = nil) -> AgentRuntimeEvent {
            AgentRuntimeEvent(sessionID: Self.session, at: at, body: .itemUpserted(AgentRuntimeItem(
                itemID: id, turnID: "t1", parentItemID: parent, kind: kind, status: .running, text: text,
                toolName: tool, input: tool == "Bash" ? .object(["command": .string("rm -rf build/")]) : nil)))
        }
        func request(_ status: AgentRequestStatus) -> AgentRuntimeEvent {
            let request = AgentRuntimeRequest(
                requestID: "req-1", itemID: "sub:bash", turnID: "t1", kind: .command, status: status,
                responseCapability: .live(supportsFeedback: true), createdAt: at, toolName: "Bash")
            return AgentRuntimeEvent(sessionID: Self.session, at: at,
                                     body: status == .pending ? .requestOpened(request) : .requestResolved(request))
        }
        var events = [
            item("prompt", .userMessage, "Workspace context"),
            AgentRuntimeEvent(sessionID: Self.session, at: at, body: .turnStarted(
                AgentRuntimeTurnStarted(turnID: "t1", status: .running, userItemID: "prompt"))),
            item("task", .toolCall, tool: "Task"),
            item("study", parent: "task", .assistantMessage, "Studying"),
            // The subagent's own subagent, and the command it asks to run.
            item("task:inner", parent: "task", .toolCall, tool: "Task"),
            item("sub:bash", parent: "task:inner", .toolCall, tool: "Bash"),
            request(.pending),
        ]
        events += (1...3).map { item("reply:\($0)", .assistantMessage, "Still waiting \($0)") }
        try await store.append(session: Self.session, events: Self.inputs(events, prefix: "requests"))

        let chain = ["task", "task:inner", "sub:bash"]
        let newest = try await store.snapshot(session: Self.session, itemLimit: 2)
        #expect(newest.items.map(\.item.itemID) == ["reply:2", "reply:3"])
        #expect(newest.requestItems.map(\.item.itemID) == chain, "the call, then each call above it, oldest first")
        #expect(newest.requestItems.last?.item.input?["command"]?.stringValue == "rm -rf build/")
        #expect(newest.requestItems.map(\.threadID) == ["main", "task", "task:inner"])
        #expect(newest.turns.map(\.turnID) == ["t1"])
        // Read whether or not the page holds them: what fits the frame is
        // crowd's to say.
        let whole = try await store.snapshot(session: Self.session, itemLimit: 200)
        #expect(whole.items.contains { $0.item.itemID == "task" })
        #expect(whole.requestItems.map(\.item.itemID) == chain)
        // A subagent's newest page too; an older page doesn't repeat them.
        #expect(try await store.snapshot(session: Self.session, thread: "task").requestItems.map(\.item.itemID) == chain)
        let older = try await store.snapshot(session: Self.session, itemLimit: 2, beforeOrdinal: newest.items[0].ordinal)
        #expect(older.requestItems.isEmpty)

        try await store.append(session: Self.session, events: Self.inputs([request(.resolved)], prefix: "resolved"))
        #expect(try await store.snapshot(session: Self.session, itemLimit: 2).requestItems.isEmpty,
                "a settled request carries nothing")
    }

    /// With `carryOpen`, the main conversation's newest page carries its open
    /// items that are older than it, once each, and only when asked.
    @Test func theNewestPageCarriesWhatStillRunsAboveIt() async throws {
        let store = try AgentEventStore.inMemory()
        let at = "2026-12-25T18:00:00.000Z"
        func item(_ id: String, _ status: AgentItemStatus, parent: String? = nil, kind: AgentItemKind = .toolCall) -> AgentRuntimeEvent {
            AgentRuntimeEvent(sessionID: Self.session, at: at, body: .itemUpserted(AgentRuntimeItem(
                itemID: id, turnID: "t1", parentItemID: parent, kind: kind, status: status, toolName: "Bash")))
        }
        let request = AgentRuntimeRequest(
            requestID: "req-1", itemID: "asks", turnID: "t1", kind: .command, status: .pending,
            responseCapability: .live(supportsFeedback: true), createdAt: at, toolName: "Bash")
        try await store.append(session: Self.session, events: Self.inputs([
            AgentRuntimeEvent(sessionID: Self.session, at: at, body: .turnStarted(
                AgentRuntimeTurnStarted(turnID: "t1", status: .running))),
            item("list", .running, kind: .todoList), item("runs", .running), item("done", .completed),
            item("asks", .waiting), item("child", .running, parent: "runs"),
            AgentRuntimeEvent(sessionID: Self.session, at: at, body: .requestOpened(request)),
            item("new:1", .running), item("new:2", .completed),
        ], prefix: "open"))

        let page = try await store.snapshot(session: Self.session, itemLimit: 2, carryOpen: true)
        #expect(page.items.map(\.item.itemID) == ["new:1", "new:2"])
        #expect(page.openItems.map(\.item.itemID) == ["runs"],
                "not the request's call, the task list, a subagent's item, or one the page holds")
        #expect(page.requestItems.map(\.item.itemID) == ["asks"])
        #expect(page.turns.map(\.turnID) == ["t1"])
        // Not unasked, nor with a page that holds everything, nor an older one.
        #expect(try await store.snapshot(session: Self.session, itemLimit: 2).openItems.isEmpty)
        #expect(try await store.snapshot(session: Self.session, carryOpen: true).openItems.isEmpty)
        #expect(try await store.snapshot(
            session: Self.session, itemLimit: 1, beforeOrdinal: page.items[0].ordinal, carryOpen: true).openItems.isEmpty)
        // A subagent's thread has none of its own beside it.
        #expect(try await store.snapshot(session: Self.session, thread: "runs", itemLimit: 0, carryOpen: true).openItems.isEmpty)
    }

    /// The newest page carries the main conversation's most recently updated
    /// task list, wherever its item sits (crow#1628).
    @Test func snapshotsCarryTheCurrentTaskListWhereverItSits() async throws {
        let store = try AgentEventStore.inMemory()
        try await store.append(session: Self.session, events: try Self.inputs("task-progress"))
        let mainList = "item:claude:toolu_01TodoProgress1#todo_list"
        let newest = try await store.snapshot(session: Self.session, itemLimit: 1)
        #expect(!newest.items.contains { $0.item.itemID == mainList }, "the page is only the reply")
        #expect(newest.taskList?.item.itemID == mainList)
        #expect(newest.taskList?.item.todos?.count == 5)
        #expect(try await store.snapshot(session: Self.session, itemLimit: 1, beforeOrdinal: 4).taskList == nil,
                "an older page doesn't repeat it")

        let turn = "turn:claude:0a1b2c3d-1628-4a6b-8c7d-000000000006"
        func list(_ id: String, parent: String? = nil, _ content: String) -> AgentEventInput {
            AgentEventInput(eventID: "crowd:\(id):\(content)", event: AgentRuntimeEvent(
                sessionID: Self.session, at: "2026-12-08T20:00:00.000Z",
                body: .itemUpserted(AgentRuntimeItem(
                    itemID: id, turnID: turn, parentItemID: parent, kind: .todoList, status: .running,
                    todos: [AgentRuntimeTodo(content: content, status: .pending)]))))
        }
        // A subagent's list isn't the session's.
        try await store.append(session: Self.session, events: [list("sub#todo_list", parent: "item:claude:task", "Sub")])
        #expect(try await store.snapshot(session: Self.session, itemLimit: 1).taskList?.item.itemID == mainList)
        // A newer list takes over; an update to the first makes it the latest again.
        try await store.append(session: Self.session, events: [list("next#todo_list", "Next")])
        #expect(try await store.snapshot(session: Self.session, itemLimit: 1).taskList?.item.itemID == "next#todo_list")
        try await store.append(session: Self.session, events: [list(mainList, "Again")])
        let again = try await store.snapshot(session: Self.session, itemLimit: 1).taskList
        #expect(again?.item.itemID == mainList)
        #expect(again?.item.todos?.first?.content == "Again")

        let none = UUID()
        try await store.append(session: none, events: try Self.inputs("thinking-and-bash", session: none))
        #expect(try await store.snapshot(session: none).taskList == nil, "a session with no list has none")
    }

    /// Every page carries the tasks its reader needs (crow#1698): the live
    /// ones, and the ended ones its items launched or its turns woke on.
    @Test func snapshotsCarryTheTasksTheirPageNeeds() async throws {
        let store = try AgentEventStore.inMemory()
        let inputs = try Self.inputs("background-tasks")
        let parity = "bnteuyrlu", monitor = "bqx595gla", survey = "a7d6c3dd1a28e6929", ambient = "w0live"
        // The launching turn has ended with all four running: the page is only
        // its last reply, and every live task comes with it, ambient included.
        try await store.append(session: Self.session, events: Array(inputs.prefix(15)))
        let running = try await store.snapshot(session: Self.session, itemLimit: 1)
        #expect(running.items.map(\.item.itemID) == ["item:claude:msg_01BgLaunch1#0"])
        #expect(running.tasks.map(\.taskID) == [parity, monitor, survey, ambient])
        #expect(running.tasks.allSatisfy { $0.status == .running })
        #expect(running.tasks.first?.itemID == "item:claude:toolu_01BgParity1")

        // All ended. A page with their calls carries those three; the ambient
        // task launched nothing in it and woke nothing.
        try await store.append(session: Self.session, events: Array(inputs.dropFirst(15)))
        let whole = try await store.snapshot(session: Self.session)
        #expect(whole.tasks.map(\.taskID) == [parity, monitor, survey])
        #expect(whole.tasks.map(\.status) == [.completed, .stopped, .completed])
        // A page holding only the last wake's reply: its turn woke on the
        // parity run, so that task comes with it.
        let last = try await store.snapshot(session: Self.session, itemLimit: 1)
        #expect(last.items.map(\.item.itemID) == ["item:claude:msg_01BgWake3#0"])
        #expect(last.tasks.map(\.taskID) == [parity])
        // An older page carries its own.
        let older = try await store.snapshot(session: Self.session, itemLimit: 1, beforeOrdinal: 5)
        #expect(older.items.map(\.item.itemID) == ["item:claude:toolu_01BgSurvey1"])
        #expect(older.tasks.map(\.taskID) == [survey])
    }

    @Test func reopeningGivesTheSameRowsWithNoJSONLAndNoRunner() async throws {
        let dir = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let waiting = UUID()
        let asking = UUID()
        let done = UUID()
        let store = try AgentEventStore(directory: dir)
        try await store.append(session: waiting, events: Array(try Self.inputs("approval-always-allow", session: waiting).prefix(5)))
        try await store.append(session: asking, events: Array(try Self.inputs("question-after-restart", session: asking).prefix(9)))
        try await store.append(session: done, events: try Self.inputs("subagent", session: done))
        let rows = try await store.statusRows()
        let cold = try await store.coldLoad()
        await store.close()

        let reopened = try AgentEventStore(directory: dir)
        #expect(try await reopened.statusRows() == rows)
        #expect(try await reopened.coldLoad() == cold)
        #expect(rows.count == 3)
        #expect(cold.rows == rows)
        #expect(cold.pendingRequests[waiting]?.map(\.kind) == [.command])
        #expect(cold.pendingRequests[asking]?.first?.responseCapability == .message)
        #expect(cold.pendingRequests[done] == nil)
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.status.sessionID, $0) })
        #expect(byID[waiting]?.status.runStatus == .waiting)
        #expect(byID[waiting]?.highWater == 5)
        #expect(byID[asking]?.status.runStatus == .failed)
        #expect(byID[done]?.status.runStatus == .completed)
        #expect(byID[done]?.highWater == 16)
        #expect(try await reopened.tasks(session: done, includeEnded: true).map(\.status) == [.completed])
        // Appending after the reopen carries on from the stored marks.
        let rest = Array(try Self.inputs("approval-always-allow", session: waiting)[5...])
        let result = try await reopened.append(session: waiting, events: rest)
        #expect(result.stored.first?.sessionSeq == 6)
        #expect(result.status.runStatus == .completed)
        await reopened.close()
    }

    // MARK: - Retention

    static let shortRetention = AgentEventRetention(eventAge: 60, minimumEventsPerSession: 3, receiptAge: 600)

    @Test func pruningWritesTheMarkFirstAndKeepsBothFloors() async throws {
        let clock = TestClock()
        let store = try AgentEventStore.inMemory(retention: Self.shortRetention, now: { clock.now })
        func add(_ count: Int, from: Int) async throws {
            try await store.append(session: Self.session, events: (from..<from + count).map {
                AgentEventInput(eventID: "e\($0)", event: Self.delta(Self.session, "\($0)"))
            })
        }
        try await add(6, from: 1)       // 1…6, old by the time we prune
        clock.advance(120)
        try await add(2, from: 7)       // 7…8, young

        // A crash after the mark and before the delete: the rows remain, but
        // no reader replays across the mark.
        await store.setStopPruneBeforeDeleting(true)
        let marked = try await store.prune()
        // The count floor keeps 6…8; the age floor alone would keep only 7…8.
        #expect(marked.prunedThrough == [Self.session: 5])
        #expect(marked.eventsDeleted == 0)
        #expect(try await store.streamMarks(session: Self.session).prunedThrough == 5)
        #expect(try await Self.rawRows(store, "SELECT COUNT(*) FROM agent_events") == [["8"]])
        let stale = try await store.events(session: Self.session, after: 2)
        #expect(stale.snapshotRequired)
        #expect(stale.events.isEmpty)
        #expect(try await store.events(session: Self.session, after: 5).events.map(\.sessionSeq) == [6, 7, 8])

        // The next run deletes what the mark covers.
        await store.setStopPruneBeforeDeleting(false)
        let pruned = try await store.prune()
        #expect(pruned.eventsDeleted == 5)
        #expect(try await Self.rawRows(store, "SELECT MIN(session_seq), MAX(session_seq) FROM agent_events")
            == [["6", "8"]])

        // Young events are kept beyond the count floor.
        try await add(5, from: 9)       // 9…13, all young
        let young = try await store.prune()
        #expect(young.prunedThrough == [Self.session: 6])  // 7… are under a minute old
        #expect(try await store.events(session: Self.session, after: 6).events.count == 7)
        // Projections stay whatever the log keeps.
        #expect(try await store.snapshot(session: Self.session).items.first?.item.text
            == (1...13).map(String.init).joined())
    }

    @Test func receiptsLiveTheirOwnAge() async throws {
        let clock = TestClock()
        let store = try AgentEventStore.inMemory(retention: Self.shortRetention, now: { clock.now })
        try await store.append(session: Self.session, events: [],
                               command: AgentCommand(id: "old", type: "send", sessionID: Self.session))
        clock.advance(500)
        try await store.recordRejection(
            command: AgentCommand(id: "young", type: "send", sessionID: Self.session), error: "no")
        clock.advance(200)
        let report = try await store.prune()
        #expect(report.receiptsDeleted == 1)
        #expect(try await store.receipt(commandID: "old") == nil)
        #expect(try await store.receipt(commandID: "young")?.status == .rejected)
    }

    @Test func aSessionGoneFromCrowLosesEveryRow() async throws {
        let store = try AgentEventStore.inMemory()
        let kept = UUID()
        let gone = UUID()
        try await store.append(session: kept, events: try Self.inputs("approval-always-allow", session: kept).prefix(5).map { $0 })
        try await store.append(session: gone, events: try Self.inputs("approval-always-allow", session: gone).prefix(5).map { $0 },
                               command: AgentCommand(id: "gone-cmd", type: "send", sessionID: gone))
        try await store.append(session: gone, events: try Self.inputs("background-tasks", session: gone).prefix(16).map { $0 })
        #expect(try await store.tasks(session: gone).count == 4)

        // An empty set (store.json failed to load) deletes nothing.
        #expect(try await store.prune(liveSessionIDs: []).sessionsDeleted.isEmpty)
        #expect(try await store.statusRows().count == 2)

        let report = try await store.prune(liveSessionIDs: [kept])
        #expect(report.sessionsDeleted == [gone])
        for table in ["agent_events", "agent_command_receipts", "agent_items", "agent_turns",
                      "agent_runtime_requests", "agent_session_status", "agent_streams", "agent_runner_cursors",
                      "agent_tasks"] {
            #expect(try await Self.rawRows(store, "SELECT COUNT(*) FROM \(table) WHERE session_id = '\(gone.uuidString)'")
                == [["0"]], "\(table)")
        }
        #expect(try await store.statusRows().map(\.status.sessionID) == [kept])
        #expect(try await store.lastEventID(runnerID: "approval-always-allow-\(gone.uuidString.prefix(4))-runner-1") == nil)

        try await store.deleteSession(kept)
        #expect(try await store.statusRows().isEmpty)
    }

    // MARK: - Deleting in steps

    static let sessionTables = [
        "agent_events", "agent_command_receipts", "agent_items", "agent_turns", "agent_runtime_requests",
        "agent_session_status", "agent_streams", "agent_runner_cursors", "agent_tasks",
    ]

    /// How many rows each table holds of `session`.
    static func rowCounts(_ store: AgentEventStore, _ session: UUID) async throws -> [String: Int] {
        var counts: [String: Int] = [:]
        for table in sessionTables {
            let rows = try await rawRows(
                store, "SELECT COUNT(*) FROM \(table) WHERE session_id = '\(session.uuidString)'")
            counts[table] = Int(rows[0][0])
        }
        return counts
    }

    /// A session long enough that its delete takes many steps of 8 rows.
    static func appendLong(_ store: AgentEventStore, _ session: UUID, turns: Int = 6, from first: Int = 0) async throws {
        for turn in first..<first + turns {
            var events = [
                AgentRuntimeEvent(sessionID: session, at: "2026-12-08T20:00:00.000Z",
                                  body: .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:\(turn)", status: .running))),
            ]
            for item in 0..<10 { events.append(delta(session, "text", item: "item:\(turn)-\(item)")) }
            try await store.append(
                session: session,
                events: events.enumerated().map {
                    AgentEventInput(eventID: "\(session.uuidString)-\(turn)-\($0)", event: $1)
                },
                command: AgentCommand(id: "\(session.uuidString)-send-\(turn)", type: "send", sessionID: session))
        }
    }

    /// Runs its body at the nth pause of a delete, and counts the pauses.
    actor Pauses {
        private(set) var count = 0
        private let bodies: [Int: @Sendable () async -> Void]
        init(_ bodies: [Int: @Sendable () async -> Void] = [:]) { self.bodies = bodies }
        func pause() async {
            count += 1
            await bodies[count]?()
        }
    }

    /// While a long session is deleted, the store serves every other one. An
    /// event of the session itself that comes in between goes with the rest.
    @Test func aLongDeleteLetsOtherSessionsInAndLeavesNoRow() async throws {
        let store = try AgentEventStore.inMemory()
        let control = try AgentEventStore.inMemory()
        let (kept, gone) = (UUID(), UUID())
        for each in [store, control] { try await Self.appendLong(each, kept) }
        try await Self.appendLong(store, gone)
        try await store.append(session: gone, events: try Self.inputs("background-tasks", session: gone))
        try await store.append(session: gone, events: try Self.inputs("approval-always-allow", session: gone).prefix(5).map { $0 })
        // More pages than one step of the vacuum returns.
        try await store.append(session: gone, events: [AgentEventInput(
            eventID: "large", event: Self.delta(gone, String(repeating: "x", count: 1_000_000), item: "item:large"))])

        let pauses = Pauses([
            1: { try? await Self.appendLong(store, kept, turns: 1, from: 6) },
            // Its events are gone by now, its items are going.
            14: { try? await Self.appendLong(store, gone, turns: 2, from: 6) },
        ])
        await store.setSteps(time: .zero) { await pauses.pause() }
        let report = try await store.prune(liveSessionIDs: [kept])

        #expect(report.sessionsDeleted == [gone])
        #expect(await pauses.count > 20)
        #expect(try await Self.rowCounts(store, gone).values.allSatisfy { $0 == 0 })
        try await Self.appendLong(control, kept, turns: 1, from: 6)
        #expect(try await Self.rowCounts(store, kept) == Self.rowCounts(control, kept))
        let snapshot = try await store.snapshot(session: kept)
        #expect(snapshot.items == (try await control.snapshot(session: kept)).items)
        #expect(snapshot.items.count == 70)
        #expect(try await Self.rawRows(store, "PRAGMA freelist_count") == [["0"]])
    }

    /// Many short sessions, each deleted in one step, leave the store to
    /// others as often as one long session does, and can be stopped as soon.
    @Test func manyShortDeletesLetOtherSessionsInToo() async throws {
        let store = try AgentEventStore.inMemory()
        let kept = UUID()
        let gone = (0..<12).map { _ in UUID() }
        for session in [kept] + gone { try await Self.appendLong(store, session, turns: 1) }
        // Long enough that no session needs a second step.
        let stopped = Pauses([5: { withUnsafeCurrentTask { $0?.cancel() } }])
        await store.setSteps(time: .seconds(60)) { await stopped.pause() }
        await #expect(throws: CancellationError.self) {
            try await Task { try await store.prune(liveSessionIDs: [kept]) }.value
        }
        #expect(try await Self.rawRows(store, "SELECT session_id FROM agent_streams").count == 1 + 12 - 5)

        let pauses = Pauses([3: { try? await Self.appendLong(store, kept, turns: 1, from: 1) }])
        await store.setSteps(time: .seconds(60)) { await pauses.pause() }
        #expect(try await store.prune(liveSessionIDs: [kept]).sessionsDeleted.count == 7)
        #expect(await pauses.count >= 7)
        #expect(try await Self.rawRows(store, "SELECT session_id FROM agent_streams") == [[kept.uuidString]])
        #expect(try await store.snapshot(session: kept).items.count == 20)
    }

    /// So do many sessions with only a few old events each.
    @Test func aFewOldEventsOfManySessionsGoInStepsToo() async throws {
        let clock = TestClock()
        let store = try AgentEventStore.inMemory(
            retention: AgentEventRetention(eventAge: 60, minimumEventsPerSession: 5, receiptAge: 3_600),
            now: { clock.now })
        for _ in 0..<6 { try await Self.appendLong(store, UUID(), turns: 1) }
        clock.advance(120)
        let pauses = Pauses()
        await store.setSteps(time: .zero) { await pauses.pause() }
        #expect(try await store.prune().eventsDeleted == 6 * 6)
        #expect(await pauses.count >= 6)
    }

    /// A reader in the middle of a delete never replays across the gap.
    @Test func aHalfDeletedSessionAsksItsReaderForASnapshot() async throws {
        let store = try AgentEventStore.inMemory()
        try await Self.appendLong(store, Self.session)
        let pages = Collected<AgentEventPage>()
        await store.setSteps(time: .zero) {
            if let page = try? await store.events(session: Self.session, after: 20) { await pages.add(page) }
        }
        try await store.deleteSession(Self.session)
        let seen = await pages.values
        #expect(!seen.isEmpty)
        #expect(seen.allSatisfy { $0.snapshotRequired && $0.events.isEmpty })
        #expect(try await Self.rowCounts(store, Self.session).values.allSatisfy { $0 == 0 })
    }

    actor Collected<Value: Sendable> {
        private(set) var values: [Value] = []
        func add(_ value: Value) { values.append(value) }
    }

    /// A crash between any two steps leaves the files as they are on disk. A
    /// store that opens them finds the session and finishes its delete.
    @Test func aDeleteCutShortAnywhereIsFinishedByTheNextPrune() async throws {
        let dir = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AgentEventStore(directory: dir)
        let (kept, gone) = (UUID(), UUID())
        try await Self.appendLong(store, kept, turns: 2)
        try await Self.appendLong(store, gone)
        let before = try await Self.rowCounts(store, kept)
        let crashes = Collected<URL>()
        await store.setSteps(time: .zero) {
            let copy = Self.temporaryDirectory()
            try? FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
            for suffix in ["", "-wal"] {
                try? FileManager.default.copyItem(
                    atPath: store.path + suffix,
                    toPath: copy.appendingPathComponent(AgentEventStore.fileName).path + suffix)
            }
            await crashes.add(copy)
        }
        try await store.prune(liveSessionIDs: [kept])
        await store.close()

        let copies = await crashes.values
        defer { for copy in copies { try? FileManager.default.removeItem(at: copy) } }
        #expect(copies.count > 10)
        for (step, copy) in copies.enumerated() {
            let reopened = try AgentEventStore(directory: copy)
            let left = try await Self.rowCounts(reopened, gone)
            // Whatever is left, the marks are, so the prune finds it.
            if left.values.contains(where: { $0 > 0 }) {
                #expect(left["agent_streams"] == 1 && left["agent_session_status"] == 1, "step \(step)")
            }
            try await reopened.prune(liveSessionIDs: [kept])
            #expect(try await Self.rowCounts(reopened, gone).values.allSatisfy { $0 == 0 }, "step \(step)")
            #expect(try await Self.rowCounts(reopened, kept) == before, "step \(step)")
            #expect(try await Self.rawRows(reopened, "PRAGMA integrity_check") == [["ok"]], "step \(step)")
            await reopened.close()
        }
    }

    /// A session that starts while crowd reads which sessions it still has is
    /// not in that list. It isn't gone.
    @Test func aSessionThatStartsWhileThePruneBeginsIsKept() async throws {
        let store = try AgentEventStore.inMemory()
        let kept = UUID()
        // The prune goes by id. The new one first, so that it is gone before
        // `gone` if it goes at all.
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let (new, gone) = (ids[0], ids[1])
        for session in [kept, gone] { try await Self.appendLong(store, session, turns: 1) }
        let asked = Collected<Bool>()
        let maintenance = Task {
            await store.runMaintenance(every: .seconds(600)) {
                try? await Self.appendLong(store, new, turns: 1)
                await asked.add(true)
                return [kept]
            }
        }
        while try await Self.rowCounts(store, gone).values.contains(where: { $0 > 0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        maintenance.cancel()
        await maintenance.value
        #expect(await asked.values.count == 1)
        #expect(try await Self.rowCounts(store, new)["agent_events"] == 11)
        #expect(try await Self.rowCounts(store, kept)["agent_events"] == 11)
    }

    /// An id the store doesn't know: nothing goes, and nothing is left.
    @Test func deletingAnUnknownSessionTouchesNoRow() async throws {
        let store = try AgentEventStore.inMemory()
        try await Self.appendLong(store, Self.session)
        let before = try await Self.rowCounts(store, Self.session)
        let unknown = UUID()
        await store.setSteps(time: .zero)
        try await store.deleteSession(unknown)
        #expect(try await Self.rowCounts(store, Self.session) == before)
        #expect(try await Self.rowCounts(store, unknown).values.allSatisfy { $0 == 0 })
        #expect(try await store.snapshot(session: Self.session).items.count == 60)
    }

    @Test func aCancelledDeleteStopsAtTheNextStepAndTheNextPruneFinishes() async throws {
        let store = try AgentEventStore.inMemory()
        let kept = UUID()
        try await Self.appendLong(store, Self.session)
        let pauses = Pauses([3: { withUnsafeCurrentTask { $0?.cancel() } }])
        await store.setSteps(time: .zero) { await pauses.pause() }
        await #expect(throws: CancellationError.self) {
            try await Task { try await store.prune(liveSessionIDs: [kept]) }.value
        }
        #expect(await pauses.count == 3)
        #expect(try await Self.rowCounts(store, Self.session)["agent_streams"] == 1)
        #expect(try await store.prune(liveSessionIDs: [kept]).sessionsDeleted == [Self.session])
        #expect(try await Self.rowCounts(store, Self.session).values.allSatisfy { $0 == 0 })
    }

    @Test func overlappingPrunesAndACloseInBetweenAreSafe() async throws {
        let dir = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (kept, first, second) = (UUID(), UUID(), UUID())
        let store = try AgentEventStore(directory: dir)
        for session in [kept, first, second] { try await Self.appendLong(store, session) }
        let before = try await Self.rowCounts(store, kept)
        await store.setSteps(time: .zero)
        async let one = store.prune(liveSessionIDs: [kept, second])
        async let two = store.prune(liveSessionIDs: [kept])
        _ = try await (one, two)
        for session in [first, second] {
            #expect(try await Self.rowCounts(store, session).values.allSatisfy { $0 == 0 })
        }

        try await Self.appendLong(store, first)
        let pauses = Pauses([4: { await store.close() }])
        await store.setSteps(time: .zero) { await pauses.pause() }
        await #expect(throws: AgentEventStoreError.closed) { try await store.prune(liveSessionIDs: [kept]) }

        let reopened = try AgentEventStore(directory: dir)
        #expect(try await Self.rowCounts(reopened, first)["agent_streams"] == 1)
        try await reopened.prune(liveSessionIDs: [kept])
        #expect(try await Self.rowCounts(reopened, first).values.allSatisfy { $0 == 0 })
        #expect(try await Self.rowCounts(reopened, kept) == before)
        await reopened.close()
    }

    /// Old events go in steps too, each at or below its session's mark as it
    /// is then: a session that went and came back in between has a new one.
    @Test func oldEventsGoInStepsAndNeverPastTheCurrentMark() async throws {
        let clock = TestClock()
        let store = try AgentEventStore.inMemory(retention: Self.shortRetention, now: { clock.now })
        let sessions = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        for session in sessions { try await Self.appendLong(store, session, turns: 2) }
        clock.advance(120)
        // The last is pruned first, so at the first pause this one is untouched.
        let back = sessions[0]
        let pauses = Pauses([1: {
            try? await store.deleteSession(back)
            try? await Self.appendLong(store, back, turns: 1, from: 2)
        }])
        await store.setSteps(time: .zero) { await pauses.pause() }
        let report = try await store.prune()
        #expect(report.prunedThrough == [sessions[0]: 19, sessions[1]: 19])
        #expect(report.eventsDeleted == 19)
        #expect(try await store.events(session: sessions[1], after: 19).events.map(\.sessionSeq) == [20, 21, 22])
        #expect(try await store.events(session: back).events.map(\.sessionSeq) == Array(1...11))
    }

    /// crowd has a runner read a switched session's earlier turns back from
    /// the transcript only while the store holds no item of it (CROW-1686).
    @Test func hasItemsTellsASessionWithATimelineFromOneWithout() async throws {
        let store = try AgentEventStore.inMemory()
        #expect(try await store.hasItems(session: Self.session) == false)
        // A notice alone (an import that failed) draws no timeline.
        let notice = AgentRuntimeEvent(
            sessionID: Self.session, runnerSeq: 1, at: "2026-12-08T20:00:00.000Z",
            body: .notice(AgentRuntimeNotice(level: .warning, code: "history_unavailable", text: "No transcript.")))
        try await store.append(session: Self.session, events: Self.inputs([notice], prefix: "notice"))
        #expect(try await store.hasItems(session: Self.session) == false)

        try await store.append(session: Self.session, events: try Self.inputs("imported-history"))
        #expect(try await store.hasItems(session: Self.session))
        #expect(try await store.hasItems(session: UUID()) == false)

        // A deferred store answers as its empty file would, without making it.
        let dir = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let deferred = AgentEventStore.deferred(directory: dir)
        #expect(try await deferred.hasItems(session: Self.session) == false)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func maintenancePrunesUntilCancelled() async throws {
        let clock = TestClock()
        let store = try AgentEventStore.inMemory(retention: Self.shortRetention, now: { clock.now })
        let gone = UUID()
        try await store.append(session: gone, events: [AgentEventInput(eventID: "g", event: Self.delta(gone, "x"))])
        let live: Set<UUID> = [Self.session]
        let task = Task { await store.runMaintenance(every: .milliseconds(20)) { live } }
        var waited = 0
        while try await !store.statusRows().isEmpty, waited < 200 {
            try await Task.sleep(for: .milliseconds(10))
            waited += 1
        }
        #expect(try await store.statusRows().isEmpty)
        task.cancel()
        await task.value
    }
}
