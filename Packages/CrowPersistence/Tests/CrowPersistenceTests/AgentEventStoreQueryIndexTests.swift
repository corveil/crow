import Foundation
import Testing
@testable import CrowCore
@testable import CrowPersistence

/// A snapshot reads its page, not the session's whole history, and the
/// indexes it does that by arrive without a schema change. Every store is in
/// memory or in a temporary directory (ADR 0012).
@Suite struct AgentEventStoreQueryIndexTests {
    typealias Base = AgentEventStoreTests

    static let names = ["agent_items_task_list", "agent_tasks_ended_item", "agent_turns_tokens"]

    // MARK: - Synthetic sessions

    /// SplitMix64, so a failing seed can be run again.
    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// A random session: turns that end or are cut off, some woken by a task;
    /// calls of the main conversation and of subagents; task lists of both,
    /// updated again later; tasks that run, progress and end, with and
    /// without a launching call; and events that change earlier rows.
    static func events(seed: UInt64, session: UUID, turns: Int) -> [AgentEventInput] {
        var random = Seeded(state: seed)
        func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &random) < percent }
        var bodies: [AgentRuntimeEventBody] = []
        var calls: [(id: String, turn: String)] = []
        var lists: [(id: String, turn: String, parent: String?)] = []
        var tasks: [AgentRuntimeTask] = []
        func at(_ second: Int) -> String {
            String(format: "2026-12-08T%02d:%02d:%02d.000Z", second / 3_600 % 24, second / 60 % 60, second % 60)
        }
        for number in 0..<turns {
            let turn = "turn:\(number)"
            let cause = chance(40) ? tasks.randomElement(using: &random).map {
                AgentRuntimeTurnCause(kind: .taskNotification, taskID: $0.taskID)
            } : nil
            bodies.append(.turnStarted(AgentRuntimeTurnStarted(turnID: turn, status: .running, cause: cause)))
            for step in 0..<Int.random(in: 1...8, using: &random) {
                let id = "item:\(number).\(step)"
                let parent = chance(35) ? calls.randomElement(using: &random)?.id : nil
                switch Int.random(in: 0..<10, using: &random) {
                case 0..<2:
                    bodies.append(.itemUpserted(AgentRuntimeItem(
                        itemID: id, turnID: turn, parentItemID: parent, kind: .assistantMessage, status: .completed,
                        text: String(repeating: "word ", count: Int.random(in: 1...60, using: &random)))))
                case 2:
                    lists.append((id, turn, parent))
                    fallthrough
                case 3:
                    guard let list = lists.randomElement(using: &random) else { continue }
                    bodies.append(.itemUpserted(AgentRuntimeItem(
                        itemID: list.id, turnID: list.turn, parentItemID: list.parent, kind: .todoList,
                        status: chance(50) ? .running : .completed,
                        todos: [AgentRuntimeTodo(content: "step \(id)", status: .pending)])))
                default:
                    calls.append((id, turn))
                    bodies.append(.itemUpserted(AgentRuntimeItem(
                        itemID: id, turnID: turn, parentItemID: parent, kind: .toolCall,
                        status: chance(20) ? .running : .completed, toolName: "Bash")))
                    guard chance(60) else { continue }
                    let task = AgentRuntimeTask(
                        taskID: "task:\(number).\(step)", kind: .shell, status: .running, description: "run",
                        itemID: chance(85) ? id : nil, startedAt: at(Int.random(in: 0..<40, using: &random)),
                        isBackgrounded: true)
                    tasks.append(task)
                    bodies.append(.taskUpdated(task))
                }
                if chance(50), let index = tasks.indices.randomElement(using: &random) {
                    tasks[index].status = [.running, .completed, .failed, .stopped].randomElement(using: &random)!
                    tasks[index].summary = "now \(id)"
                    bodies.append(.taskUpdated(tasks[index]))
                }
            }
            if chance(80) {
                bodies.append(.turnCompleted(AgentRuntimeTurnCompleted(
                    turnID: turn, status: .completed,
                    usage: AgentRuntimeTurnUsage(
                        totalInputTokens: Int.random(in: 0...5_000, using: &random),
                        outputTokens: Int.random(in: 0...500, using: &random)),
                    durationMs: 10)))
            }
        }
        return bodies.enumerated().map { index, body in
            AgentEventInput(
                eventID: "crowd:\(session.uuidString):\(index)",
                event: AgentRuntimeEvent(sessionID: session, at: at(index), body: body))
        }
    }

    // MARK: - Helpers

    static func indexes(_ store: AgentEventStore) async throws -> [String] {
        try await store.rawRowsForTests("""
            SELECT name FROM sqlite_master WHERE type = 'index'
              AND name IN (\(names.map { "'\($0)'" }.joined(separator: ", "))) ORDER BY name
            """).map { $0[0] }
    }

    static func dropIndexes(_ db: SQLiteConnection) throws {
        for name in names { try db.run("DROP INDEX \(name)") }
    }

    /// A file as a crowd before the indexes left it, holding one session.
    static func olderFile(in dir: URL, turns: Int = 30) async throws {
        let store = try AgentEventStore(directory: dir)
        try await store.append(session: Base.session, events: events(seed: 7, session: Base.session, turns: turns))
        await store.close()
        let db = try SQLiteConnection(path: store.path)
        try dropIndexes(db)
        db.close()
    }

    // MARK: - Answers

    /// Every page of every thread carries what a plain read of all the
    /// session's rows says it should, with the indexes and without.
    @Test(arguments: 0..<24)
    func everyPageCarriesWhatAFullReadSaysItShould(_ seed: Int) async throws {
        let store = try AgentEventStore.inMemory()
        let plain = try AgentEventStore.inMemory()
        for name in Self.names { _ = try await plain.rawRowsForTests("DROP INDEX \(name)") }
        let other = UUID()
        for target in [store, plain] {
            try await target.append(session: other, events: Self.events(seed: 900, session: other, turns: 12))
            let inputs = Self.events(seed: UInt64(seed), session: Base.session, turns: 4 + seed * 2)
            for start in stride(from: 0, to: inputs.count, by: 9) {
                try await target.append(session: Base.session, events: Array(inputs[start..<min(start + 9, inputs.count)]))
            }
        }

        let whole = try await store.snapshot(session: Base.session, thread: nil, itemLimit: 100_000, maxBytes: .max)
        let allTasks = try await store.tasks(session: Base.session, includeEnded: true)
        let tokens = try await store.rawRowsForTests("""
            SELECT payload_json FROM agent_turns WHERE session_id = '\(Base.session.uuidString)'
            """).map { try JSONDecoder().decode(AgentTurnProjection.self, from: Data($0[0].utf8)) }
            .reduce(Int64(0)) { $0 + Int64(($1.usage?.totalInputTokens ?? 0) + ($1.usage?.outputTokens ?? 0)) }
        let list = whole.items
            .filter { $0.item.kind == .todoList && $0.item.parentItemID == nil }
            .max { ($0.updatedSessionSeq, $0.ordinal) < ($1.updatedSessionSeq, $1.ordinal) }

        for thread in Set(whole.items.map(\.threadID)).sorted() {
            var before: Int64?
            repeat {
                let page = try await store.snapshot(
                    session: Base.session, thread: thread, itemLimit: 5, beforeOrdinal: before, carryOpen: true)
                #expect(page == (try await plain.snapshot(
                    session: Base.session, thread: thread, itemLimit: 5, beforeOrdinal: before, carryOpen: true)))
                let held = Set((page.items + page.requestItems + page.openItems).map(\.item.itemID))
                let woke = Set(page.turns.compactMap { $0.cause?.taskID })
                #expect(page.tasks == allTasks.filter {
                    $0.status == .running || woke.contains($0.taskID) || $0.itemID.map(held.contains) == true
                })
                let newest = before == nil
                #expect(page.taskList == (newest && thread == AgentProjection.mainThreadID ? list : nil))
                #expect(page.totalTokens == (newest ? tokens : nil))
                before = page.hasMoreBefore ? page.items.first?.ordinal : nil
            } while before != nil
        }
    }

    // MARK: - Plans

    /// No query of a snapshot finds its rows by the session alone, except
    /// through an index that holds only what it wants.
    @Test func noQueryOfASnapshotReadsTheWholeSession() async throws {
        let store = try AgentEventStore.inMemory()
        try await store.append(session: Base.session, events: Self.events(seed: 3, session: Base.session, turns: 120))
        let appended = Set(try await store.preparedSQLForTests())
        let newest = try await store.snapshot(session: Base.session, itemLimit: 6, carryOpen: true)
        _ = try await store.snapshot(session: Base.session, itemLimit: 6, beforeOrdinal: newest.items[0].ordinal)
        _ = try await store.snapshot(session: Base.session, thread: nil, itemLimit: 6)
        // As many items as a browser's page holds at most.
        let full = try await store.snapshot(session: Base.session, itemLimit: 200, carryOpen: true)
        #expect(full.items.count == 200)
        let reads = try await store.preparedSQLForTests().filter { sql in
            !appended.contains(sql) && ["agent_items", "agent_tasks", "agent_turns"].contains { sql.contains("FROM \($0)") }
        }
        #expect(reads.count >= 6)
        var used: Set<String> = []
        for sql in reads {
            for step in try await store.rawRowsForTests("EXPLAIN QUERY PLAN \(sql)").map({ $0[3] }) {
                let index = Self.names.first(where: step.contains)
                if let index { used.insert(index) }
                #expect(!step.hasPrefix("SCAN"), "\(step)\n\(sql)")
                let bySessionAlone = step.hasSuffix("(session_id=?)")
                #expect(!bySessionAlone || index == "agent_items_task_list" || index == "agent_turns_tokens", "\(step)\n\(sql)")
                #expect(index != "agent_turns_tokens" || step.contains("COVERING"), "\(step)")
                #expect(!step.contains("TEMP B-TREE"), "\(step)\n\(sql)")
            }
        }
        #expect(used == Set(Self.names))
    }

    // MARK: - Building

    /// A new file has them from the start. They don't raise the schema
    /// version, so an older crowd still opens the file.
    @Test func aNewFileHasThemAndKeepsItsVersion() async throws {
        let dir = Base.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AgentEventStore(directory: dir)
        #expect(try await Self.indexes(store) == Self.names)
        #expect(try await store.schemaVersion() == 3)
        #expect(try await store.buildQueryIndexes().isEmpty)
        await store.close()
    }

    /// Opening an older file doesn't build them: crowd's startup waits for
    /// that. Maintenance does, and the open store's statements pick them up.
    @Test func maintenanceBuildsThemInAnOlderFile() async throws {
        let dir = Base.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Self.olderFile(in: dir)
        let store = try AgentEventStore(directory: dir)
        #expect(try await Self.indexes(store).isEmpty)
        let before = try await store.snapshot(session: Base.session, itemLimit: 10, carryOpen: true)

        let maintenance = Task { await store.runMaintenance(every: .seconds(600)) { nil } }
        for _ in 0..<500 where try await Self.indexes(store) != Self.names {
            try await Task.sleep(for: .milliseconds(10))
        }
        maintenance.cancel()
        await maintenance.value
        #expect(try await Self.indexes(store) == Self.names)
        #expect(try await store.schemaVersion() == 3)
        #expect(try await store.snapshot(session: Base.session, itemLimit: 10, carryOpen: true) == before)
        #expect(try await store.rawRowsForTests("PRAGMA integrity_check") == [["ok"]])
        await store.close()
    }

    /// Cut off part-way, a build leaves whole indexes or none, and the next
    /// one builds what is missing.
    @Test func aBuildCutOffIsFinishedByTheNext() async throws {
        let dir = Base.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Self.olderFile(in: dir)
        let store = try AgentEventStore(directory: dir)
        let build = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.buildQueryIndexes()
        }
        await #expect(throws: CancellationError.self) { try await build.value }
        #expect(try await Self.indexes(store).isEmpty)

        _ = try await store.rawRowsForTests(AgentEventStoreSchema.queryIndexes[1].create)
        #expect(try await store.buildQueryIndexes() == [Self.names[0], Self.names[2]])
        #expect(try await Self.indexes(store) == Self.names)
        await store.close()
    }

    /// Events that arrive during a build are stored, and indexed.
    @Test func appendsDuringABuildAreIndexedToo() async throws {
        let dir = Base.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Self.olderFile(in: dir, turns: 60)
        let store = try AgentEventStore(directory: dir)
        let other = UUID()
        let inputs = Self.events(seed: 11, session: other, turns: 60)
        async let built = store.buildQueryIndexes(rowsPerStep: 1)
        for input in inputs { try await store.append(session: other, events: [input]) }
        #expect(try await built == Self.names)
        #expect(try await store.streamMarks(session: other).highWater == Int64(inputs.count))
        #expect(try await store.rawRowsForTests("PRAGMA integrity_check") == [["ok"]])
        await store.close()
    }
}
