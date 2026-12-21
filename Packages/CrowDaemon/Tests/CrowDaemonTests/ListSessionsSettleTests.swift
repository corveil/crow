import Foundation
import Testing
import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
@testable import CrowDaemon

/// crow#1827: `list-sessions` carries `settled_at`, `unsettled_at` and
/// `auto_settle` on every row, and `flags` says whether the `threads.settle`
/// trial is on, which the web sidebar gates its Settled section on.
@Suite struct ListSessionsSettleTests {
    @MainActor
    private func router(_ appState: AppState, devRoot: String) -> CommandRouter {
        makeCommandRouter(
            appState: appState,
            store: JSONStore.temporary(),
            git: GitManager(),
            devRoot: devRoot,
            cockpit: nil)
    }

    private func tempDevRoot() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-settle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        return dir.path
    }

    private func listSessions(_ router: CommandRouter) async throws -> [String: JSONValue] {
        let response = await router.handle(request: JSONRPCRequest(id: 1, method: "list-sessions"))
        #expect(response.error == nil)
        return try #require(response.result)
    }

    @Test @MainActor func everyRowCarriesTheSettleFields() async throws {
        let appState = AppState()
        var settled = Session(name: "settled")
        settled.settledAt = Date(timeIntervalSince1970: 1_797_000_000)
        settled.autoSettleDisabled = true
        var back = Session(name: "back", agentRuntime: .sdk)
        back.unsettledAt = Date(timeIntervalSince1970: 1_797_000_060)
        appState.sessions = [settled, back, Session(name: "job", kind: .job)]

        let result = try await listSessions(router(appState, devRoot: try tempDevRoot()))
        var rows: [String: [String: JSONValue]] = [:]
        for row in result["sessions"]?.arrayValue ?? [] {
            if let object = row.objectValue, let name = object["name"]?.stringValue { rows[name] = object }
        }
        #expect(rows.count == 3)
        for (name, row) in rows {
            #expect(row["settled_at"] != nil, "\(name) has no settled_at")
            #expect(row["unsettled_at"] != nil, "\(name) has no unsettled_at")
            #expect(row["auto_settle"] != nil, "\(name) has no auto_settle")
        }
        #expect(rows["settled"]?["settled_at"] == .string("2026-12-11T14:40:00.000Z"))
        #expect(rows["settled"]?["auto_settle"] == .bool(false))
        #expect(rows["back"]?["settled_at"] == .null)
        #expect(rows["back"]?["unsettled_at"] == .string("2026-12-11T14:41:00.000Z"))
        #expect(rows["back"]?["auto_settle"] == .bool(true))
    }

    @Test @MainActor func flagsSayWhetherThreadsSettleIsOn() async throws {
        let devRoot = try tempDevRoot()
        let appState = AppState()
        appState.sessions = [Session(name: "work")]
        let router = router(appState, devRoot: devRoot)

        var result = try await listSessions(router)
        #expect(result["flags"]?.objectValue?["threads.settle"] == .bool(false), "off by default")

        var config = AppConfig()
        try ExperimentFlags.startTrial(.threadsSettle, now: Date(), in: &config)
        try ConfigStore.saveConfig(config, devRoot: devRoot)
        result = try await listSessions(router)
        #expect(result["flags"]?.objectValue?["threads.settle"] == .bool(true))
    }
}
