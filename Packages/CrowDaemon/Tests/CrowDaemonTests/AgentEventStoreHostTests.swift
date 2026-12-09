import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing

@testable import CrowDaemon

/// crow#1677: the event store follows the SDK runtime flag while crowd runs.
/// A crowd that started with the runtime off holds a deferred store that
/// makes no file, and opens it before the first SDK runner starts; one whose
/// store won't open starts no runner. The supervisor runs against the fake
/// world of `AgentRuntimeSupervisorTests` (nothing is spawned), and every
/// store is in that test's temp dir, never the live data directory (ADR 0012).
@Suite("Agent event store host")
struct AgentEventStoreHostTests {
    typealias Supervised = AgentRuntimeSupervisorTests
    typealias Hub = AgentEventHubTests

    static func start(_ directory: URL, enabled: Bool) async -> AgentEventStoreHost {
        await AgentEventStoreHost.start(
            directory: directory, sdkRuntimeEnabled: enabled, liveSessionIDs: { [] }, log: { _ in })
    }

    static func file(_ directory: URL) -> String {
        directory.appendingPathComponent(AgentEventStore.fileName).path
    }

    @Test("the runtime off and no file: no file at startup; on, or a file left behind: it opens")
    func opensAtStartupOnlyWhenTheRuntimeIsOnOrTheFileExists() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("store-host-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let off = root.appendingPathComponent("off")
        let offHost = await Self.start(off, enabled: false)
        #expect(await !offHost.store.isOpen)
        #expect(!FileManager.default.fileExists(atPath: Self.file(off)))
        await offHost.stop()
        #expect(!FileManager.default.fileExists(atPath: Self.file(off)))

        let on = root.appendingPathComponent("on")
        let onHost = await Self.start(on, enabled: true)
        #expect(await onHost.store.isOpen)
        #expect(FileManager.default.fileExists(atPath: Self.file(on)))
        await onHost.stop()

        // The file a run with the runtime on left opens with the runtime off.
        let again = await Self.start(on, enabled: false)
        #expect(await again.store.isOpen)
        await again.stop()
    }

    @Test("started with the runtime off, the first SDK runner opens the store: its events are stored, reach a subscriber and survive a restart")
    func runtimeTurnedOnWhileCrowdRunsStoresEvents() async throws {
        let f = try Supervised.Fixture()
        defer { f.cleanUp() }
        let data = f.root.appendingPathComponent("data")
        let host = await Self.start(data, enabled: false)
        #expect(!FileManager.default.fileExists(atPath: Self.file(data)))

        let hub = AgentEventHub(store: host.store)
        let sink = StoreAgentRuntimeEventSink(
            store: host.store, publish: { session, events in await hub.publish(session: session, events: events) })
        let supervisor = f.supervisor(sink: sink)
        let session = f.sessions.add(conversation: "conv-1")

        // The view opens before the runner starts: an empty session, not an error.
        let wire = Hub.Wire()
        await Hub.subscribe(hub, wire, connection: UUID(), session: session.id)
        #expect(wire.error(id: 1) == nil)
        #expect(wire.result(id: 1) != nil)

        _ = try await supervisor.start(session: session.id)
        #expect(await host.store.isOpen)
        #expect(FileManager.default.fileExists(atPath: Self.file(data)))

        let runner = try #require(f.world.read { $0.runners.first })
        runner.emit(f.event("turn.started"))
        runner.emit(f.event("turn.completed"))
        #expect(await Supervised.eventually { runner.snapshot { $0.acked } == 2 })
        #expect(await Supervised.eventually { wire.pushedSeqs == [1, 2] })
        #expect(try await host.store.events(session: session.id).events.count == 2)

        await supervisor.detachAll()
        await host.stop()
        let restarted = await Self.start(data, enabled: false)
        #expect(try await restarted.store.events(session: session.id).events.count == 2)
        await restarted.stop()
    }

    @Test("a store that won't open refuses every runner start, naming why, and launches nothing")
    func aStoreThatWontOpenRefusesTheStart() async throws {
        let f = try Supervised.Fixture()
        defer { f.cleanUp() }
        // A file where the data directory should be.
        let data = f.root.appendingPathComponent("data")
        try Data("not a directory".utf8).write(to: data)
        let host = await Self.start(data, enabled: true)
        #expect(await !host.store.isOpen)
        let sink = StoreAgentRuntimeEventSink(store: host.store, publish: { _, _ in })
        let supervisor = f.supervisor(sink: sink)
        let session = f.sessions.add(conversation: "conv-1")

        for _ in 0..<2 {
            do {
                _ = try await supervisor.start(session: session.id)
                Issue.record("the start wasn't refused")
            } catch AgentRuntimeError.refused(let why) {
                #expect(why.contains("couldn't open the SDK runtime's event store at \(Self.file(data))"))
            }
        }
        await #expect(throws: AgentRuntimeError.self) { try await supervisor.openEventStore() }
        #expect(f.world.read { $0.launches.isEmpty })
        #expect(supervisor.runnerInfo(session: session.id).state == .stopped)

        // Once the cause is gone, the next start opens the store and runs.
        try FileManager.default.removeItem(at: data)
        _ = try await supervisor.start(session: session.id)
        #expect(await host.store.isOpen)
        #expect(f.world.read { $0.launches.count } == 1)
        await supervisor.detachAll()
        await host.stop()
    }
}
