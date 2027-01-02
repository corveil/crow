import CrowCore
@testable import CrowPersistence
import Foundation
import Testing

/// What an update and a rollback ask a build before they give it the state (ADR 0058).
@Suite struct StateReadabilityTests {
    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("readable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func problems(in directory: URL) async -> [String: String] {
        await StateReadability.problems(
            store: directory.appendingPathComponent("store.json"), config: directory.appendingPathComponent("config.json"), events: directory)
    }

    @Test func whatThisBuildWritesItCanRead() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(await problems(in: directory).isEmpty)
        try StateReadability.write(store: StoreData(sessions: [Session(name: "one")]), config: AppConfig(), to: directory)
        let events = AgentEventStore.deferred(directory: directory)
        try await events.open()
        await events.close()
        #expect(await problems(in: directory).isEmpty)
    }

    @Test func aNewerFileIsNamedAndItsValueIsnt() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"sessions":"sk-citadel-TESTTESTTEST"}"#.utf8).write(to: directory.appendingPathComponent("store.json"))
        try Data(#"{"workspaces":"sk-citadel-TESTTESTTEST"}"#.utf8).write(to: directory.appendingPathComponent("config.json"))
        let db = try SQLiteConnection(path: directory.appendingPathComponent("agent-runtime.sqlite").path)
        try db.run("PRAGMA user_version = 9999")
        db.close()
        let found = await problems(in: directory)
        #expect(Set(found.keys) == ["store.json", "config.json", "agent-runtime.sqlite"])
        #expect(!found.values.contains { $0.contains("sk-citadel") })
        // It only looked: a store that can't be read isn't emptied or moved.
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("store.json.bak").path))
    }
}
