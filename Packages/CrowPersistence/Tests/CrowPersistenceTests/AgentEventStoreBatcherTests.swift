import Foundation
import Testing
@testable import CrowCore
@testable import CrowPersistence

/// The event store's batcher (CROW-1619): when it flushes, which snapshots it
/// drops, and what it reports. Named under `AgentEventStore` so the ticket's
/// `--filter AgentEventStore` runs it.
@Suite struct AgentEventStoreBatcherTests {
    static let session = AgentEventStoreTests.session

    static func snapshot(_ item: String, _ text: String, seq: Int64) -> AgentEventInput {
        AgentEventInput(
            eventID: "r:\(seq)", runnerID: "r",
            event: AgentRuntimeEvent(
                sessionID: session, runnerSeq: seq, at: "2026-12-08T20:00:00.000Z",
                body: .itemUpserted(AgentRuntimeItem(
                    itemID: item, turnID: "turn:t", kind: .assistantMessage, status: .running, text: text))))
    }

    static func delta(_ item: String, _ text: String, seq: Int64) -> AgentEventInput {
        AgentEventInput(
            eventID: "r:\(seq)", runnerID: "r",
            event: AgentRuntimeEvent(
                sessionID: session, runnerSeq: seq, at: "2026-12-08T20:00:00.000Z",
                body: .itemDelta(AgentRuntimeItemDelta(itemID: item, turnID: "turn:t", stream: .text, text: text))))
    }

    static func turnStarted(_ turn: String, seq: Int64) -> AgentEventInput {
        AgentEventInput(
            eventID: "r:\(seq)", runnerID: "r",
            event: AgentRuntimeEvent(
                sessionID: session, runnerSeq: seq, at: "2026-12-08T20:00:00.000Z",
                body: .turnStarted(AgentRuntimeTurnStarted(turnID: turn, status: .running))))
    }

    static func ids(_ inputs: [AgentEventInput]) -> [String] { inputs.map(\.eventID) }

    // MARK: - Superseded snapshots

    @Test func aLaterSnapshotOfTheSameItemReplacesTheEarlierOne() {
        let batch = [Self.snapshot("a", "1", seq: 1), Self.snapshot("a", "12", seq: 2), Self.snapshot("a", "123", seq: 3)]
        let (kept, dropped) = AgentEventBatcher.droppingSupersededSnapshots(batch)
        #expect(Self.ids(kept) == ["r:3"])
        #expect(Self.ids(dropped) == ["r:1", "r:2"])
    }

    @Test func anotherEntityFirstAppearingInBetweenKeepsTheEarlierSnapshot() {
        // b first appears between a's snapshots: dropping a@1 would put b first.
        let batch = [Self.snapshot("a", "1", seq: 1), Self.snapshot("b", "x", seq: 2), Self.snapshot("a", "12", seq: 3)]
        #expect(Self.ids(AgentEventBatcher.droppingSupersededSnapshots(batch).kept) == ["r:1", "r:2", "r:3"])

        // So does a turn first appearing in between.
        let withTurn = [Self.snapshot("a", "1", seq: 1), Self.turnStarted("turn:2", seq: 2), Self.snapshot("a", "12", seq: 3)]
        #expect(AgentEventBatcher.droppingSupersededSnapshots(withTurn).dropped.isEmpty)
    }

    @Test func anEntitySeenEarlierDoesNotBlockTheDrop() {
        // b first appeared before a's first snapshot, so b@3 between a's two
        // snapshots doesn't block dropping a@2. But a first appears between
        // b's two, so b@1 stays: dropping it would put a ahead of b.
        let batch = [
            Self.snapshot("b", "x", seq: 1), Self.snapshot("a", "1", seq: 2),
            Self.snapshot("b", "xy", seq: 3), Self.snapshot("a", "12", seq: 4),
        ]
        let (kept, dropped) = AgentEventBatcher.droppingSupersededSnapshots(batch)
        #expect(Self.ids(dropped) == ["r:2"])
        #expect(Self.ids(kept) == ["r:1", "r:3", "r:4"])
    }

    @Test func deltasAreNeverDroppedAndKeepTheirPlace() {
        let batch = [
            Self.snapshot("a", "1", seq: 1), Self.delta("a", "2", seq: 2), Self.snapshot("a", "12", seq: 3),
            Self.delta("a", "3", seq: 4),
        ]
        let (kept, dropped) = AgentEventBatcher.droppingSupersededSnapshots(batch)
        #expect(Self.ids(dropped) == ["r:1"])
        #expect(Self.ids(kept) == ["r:2", "r:3", "r:4"])
    }

    @Test func droppingNeverChangesTheProjections() throws {
        // Every scenario projects the same with its superseded snapshots
        // dropped (a tool call's `running` snapshot before its `completed` one).
        for name in AgentEventStoreTests.scenarios {
            let events = try AgentEventStoreTests.events(name)
            let inputs = AgentEventStoreTests.inputs(events, prefix: name)
            let (kept, _) = AgentEventBatcher.droppingSupersededSnapshots(inputs)
            var all = AgentProjectionState(sessionID: Self.session)
            var trimmed = AgentProjectionState(sessionID: Self.session)
            AgentProjection.apply(inputs.map(\.event), to: &all)
            AgentProjection.apply(kept.map(\.event), to: &trimmed)
            #expect(trimmed.orderedItems.map(\.item) == all.orderedItems.map(\.item), "\(name)")
            #expect(trimmed.status == all.status, "\(name)")
        }
    }

    // MARK: - Flushing

    /// Records reports, and holds every `sleep` until the test releases it.
    actor Harness {
        var reports: [AgentEventBatchReport] = []
        var commits: [[String]] = []
        var sleepers: [CheckedContinuation<Void, Never>] = []
        var failNext = false

        func record(_ report: AgentEventBatchReport) { reports.append(report) }

        func commit(_ batch: [AgentEventInput]) throws -> AgentAppendResult {
            commits.append(batch.map(\.eventID))
            try failIfAsked()
            return AgentAppendResult(
                sessionID: AgentEventStoreBatcherTests.session,
                stored: batch.map { AgentStoredEvent(eventID: $0.eventID, event: $0.event) },
                duplicateEventIDs: [], replayedReceipt: nil, resultSessionSeq: 0, highWater: 0,
                status: AgentSessionStatus(sessionID: AgentEventStoreBatcherTests.session))
        }

        func sleep() async {
            await withCheckedContinuation { sleepers.append($0) }
        }

        func wakeSleepers() {
            for sleeper in sleepers { sleeper.resume() }
            sleepers.removeAll()
        }

        func failIfAsked() throws {
            if failNext {
                failNext = false
                throw AgentEventStoreError.closed
            }
        }

        func setFailNext() { failNext = true }
        var sleeperCount: Int { sleepers.count }
        var reportCount: Int { reports.count }
    }

    static func batcher(_ harness: Harness, limits: AgentEventBatcher.Limits = .init()) -> AgentEventBatcher {
        AgentEventBatcher(
            sessionID: session, limits: limits,
            sleep: { _ in await harness.sleep() },
            commit: { try await harness.commit($0) },
            report: { await harness.record($0) })
    }

    static func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out")
    }

    @Test func flushesAtSixtyFourEventsWithoutWaiting() async throws {
        let harness = Harness()
        let batcher = Self.batcher(harness)
        for seq in 1...64 { await batcher.add(Self.delta("a", "x", seq: Int64(seq))) }
        // The 64th add returned after the commit.
        #expect(await harness.commits.map(\.count) == [64])
        #expect(await harness.reports.first?.acknowledgedEventIDs.count == 64)
        await harness.wakeSleepers()
    }

    @Test func flushesAtTheByteCap() async throws {
        let harness = Harness()
        let batcher = Self.batcher(harness, limits: .init(maxBytes: 600))
        let big = String(repeating: "x", count: 250)
        await batcher.add(Self.delta("a", big, seq: 1))
        #expect(await harness.commits.isEmpty)
        await batcher.add(Self.delta("a", big, seq: 2))
        #expect(await harness.commits == [["r:1", "r:2"]])
        await harness.wakeSleepers()
    }

    @Test func flushesWhenTheHoldEnds() async throws {
        let harness = Harness()
        let batcher = Self.batcher(harness)
        await batcher.add(Self.delta("a", "x", seq: 1))
        await batcher.add(Self.delta("a", "y", seq: 2))
        try await Self.waitUntil { await harness.sleeperCount == 1 }  // one hold per batch
        #expect(await harness.commits.isEmpty)
        await harness.wakeSleepers()
        try await Self.waitUntil { await harness.reportCount == 1 }
        #expect(await harness.commits == [["r:1", "r:2"]])
    }

    @Test func reportsAckSupersededSnapshotsButNothingOnFailure() async throws {
        let harness = Harness()
        let batcher = Self.batcher(harness)
        await batcher.add(Self.snapshot("a", "1", seq: 1))
        await batcher.add(Self.snapshot("a", "12", seq: 2))
        await batcher.flush()
        let report = try #require(await harness.reports.first)
        #expect(await harness.commits == [["r:2"]])
        #expect(report.supersededEventIDs == ["r:1"])
        #expect(report.storedEventIDs == ["r:2"])
        #expect(report.acknowledgedEventIDs == ["r:1", "r:2"])

        await harness.setFailNext()
        await batcher.add(Self.snapshot("a", "123", seq: 3))
        await batcher.flush()
        let failed = try #require(await harness.reports.last)
        #expect(failed.result == nil)
        #expect(failed.error != nil)
        #expect(failed.acknowledgedEventIDs.isEmpty)
        await harness.wakeSleepers()
    }

    /// A failed batch keeps its events, and they commit ahead of the next
    /// batch. Otherwise the next batch would move the runner's cursor past
    /// them, and the runner's resend would come back as duplicates, acked but
    /// never stored.
    @Test func aFailedBatchCommitsAheadOfTheNextAndIsNeverAckedAsADuplicate() async throws {
        let store = try AgentEventStore.inMemory()
        let harness = Harness()
        let batcher = AgentEventBatcher(
            sessionID: Self.session, limits: .init(maxEvents: 2),
            sleep: { _ in await harness.sleep() },
            commit: { inputs in
                try await harness.failIfAsked()
                return try await store.append(session: Self.session, events: inputs)
            },
            report: { await harness.record($0) })
        let inputs = (1...4).map { Self.delta("a", "\($0)", seq: Int64($0)) }

        await harness.setFailNext()
        for input in inputs.prefix(2) { await batcher.add(input) }
        let failed = try #require(await harness.reports.last)
        #expect(failed.error != nil)
        #expect(failed.acknowledgedEventIDs.isEmpty)

        for input in inputs.suffix(2) { await batcher.add(input) }
        let next = try #require(await harness.reports.last)
        #expect(next.eventIDs == ["r:1", "r:2", "r:3", "r:4"])
        #expect(next.storedEventIDs == ["r:1", "r:2", "r:3", "r:4"])
        #expect(next.acknowledgedEventIDs == ["r:1", "r:2", "r:3", "r:4"])

        // The runner's resend of everything is now truly duplicate.
        let resend = try await store.append(session: Self.session, events: inputs)
        #expect(resend.stored.isEmpty)
        #expect(resend.duplicateEventIDs == ["r:1", "r:2", "r:3", "r:4"])
        let stored = try await store.events(session: Self.session).events
        #expect(stored.map(\.runnerSeq) == [1, 2, 3, 4])
        #expect(try await store.lastEventID(runnerID: "r") == "r:4")
        await harness.wakeSleepers()
    }

    /// With nothing newer to flush, a failed batch is tried again after
    /// `retryDelay`.
    @Test func aFailedBatchIsRetriedAfterTheRetryDelay() async throws {
        let harness = Harness()
        let batcher = Self.batcher(harness)
        await harness.setFailNext()
        await batcher.add(Self.delta("a", "x", seq: 1))
        await batcher.flush()
        #expect(await harness.reports.last?.error != nil)
        // The cancelled hold's sleep and the retry's.
        try await Self.waitUntil { await harness.sleeperCount == 2 }
        #expect(await harness.reportCount == 1)
        await harness.wakeSleepers()
        try await Self.waitUntil { await harness.reportCount == 2 }
        #expect(await harness.commits == [["r:1"], ["r:1"]])
        #expect(await harness.reports.last?.acknowledgedEventIDs == ["r:1"])
    }

    @Test func batchesCommitInOrder() async throws {
        let harness = Harness()
        let batcher = Self.batcher(harness, limits: .init(maxEvents: 2))
        for seq in 1...9 { await batcher.add(Self.delta("a", "x", seq: Int64(seq))) }
        await batcher.add(Self.delta("a", "x", seq: 10))
        await batcher.flush()
        #expect(await harness.commits.map(\.count) == [2, 2, 2, 2, 2])
        #expect(await harness.commits.flatMap { $0 } == (1...10).map { "r:\($0)" })
        await harness.wakeSleepers()
    }

    @Test func aStoreBackedBatcherStoresAScenarioAndAcksEveryEvent() async throws {
        let store = try AgentEventStore.inMemory()
        let harness = Harness()
        let batcher = AgentEventBatcher(
            store: store, sessionID: Self.session, sleep: { _ in await harness.sleep() },
            report: { await harness.record($0) })
        let inputs = try AgentEventStoreTests.inputs("subagent")
        for input in inputs { await batcher.add(input) }
        await batcher.flush()
        let acked = await harness.reports.flatMap(\.acknowledgedEventIDs)
        #expect(acked == inputs.map(\.eventID))
        let snapshot = try await store.snapshot(session: Self.session, thread: nil)
        #expect(snapshot.status?.runStatus == .completed)
        #expect(snapshot.items.count == 5)
        await harness.wakeSleepers()
    }
}
