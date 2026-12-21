import Foundation
import Testing
import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
@testable import CrowDaemon

/// crow#1826: the `group-*` RPCs and `group_id` on `list-sessions`, through the
/// daemon's real router. Each read reconciles, so `group-list` and the rows
/// always agree.
@Suite struct GroupRPCHandlerTests {
    @MainActor
    private func router(_ appState: AppState, store: JSONStore = .temporary(), devRoot: String) -> CommandRouter {
        makeCommandRouter(appState: appState, store: store, git: GitManager(), devRoot: devRoot, cockpit: nil)
    }

    private func tempDevRoot(groupsOn: Bool = false) throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-groups-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        if groupsOn {
            var config = AppConfig()
            try ExperimentFlags.startTrial(.threadsGroups, now: Date(), in: &config)
            try ConfigStore.saveConfig(config, devRoot: dir.path)
        }
        return dir.path
    }

    private func call(
        _ router: CommandRouter, _ method: String, _ params: [String: JSONValue] = [:]
    ) async -> JSONRPCResponse {
        await router.handle(request: JSONRPCRequest(id: 1, method: method, params: params))
    }

    private func ok(
        _ router: CommandRouter, _ method: String, _ params: [String: JSONValue] = [:]
    ) async throws -> [String: JSONValue] {
        let response = await call(router, method, params)
        #expect(response.error == nil, "\(method): \(response.error?.message ?? "")")
        return try #require(response.result)
    }

    /// session id → `group_id` from `list-sessions` (nil for null).
    private func rowGroups(_ router: CommandRouter) async throws -> [String: String?] {
        let result = try await ok(router, "list-sessions")
        var out: [String: String?] = [:]
        for row in result["sessions"]?.arrayValue ?? [] {
            guard let object = row.objectValue, let id = object["id"]?.stringValue else { continue }
            out[id] = object["group_id"]?.stringValue
        }
        return out
    }

    @Test @MainActor func byHandTheVerbsAndTheRowsAgree() async throws {
        let appState = AppState()
        let a = Session(name: "a", kind: .work)
        let b = Session(name: "b", kind: .work)
        let manager = Session(name: "m", kind: .manager)
        appState.sessions = [a, b, manager]
        let router = router(appState, devRoot: try tempDevRoot())

        let created = try await ok(router, "group-create", ["name": .string("  Release ")])
        let group = try #require(created["group"]?.objectValue)
        #expect(group["name"] == .string("Release"))
        #expect(group["origin"] == .string("manual"))
        #expect(group["member_ids"] == .array([]))
        let groupID = try #require(group["id"]?.stringValue)

        let added = try await ok(router, "group-add", [
            "group_id": .string(groupID),
            "session_ids": .array([.string(b.id.uuidString), .string(a.id.uuidString)]),
        ])
        // Members come back in the sessions' own order.
        #expect(added["group"]?.objectValue?["member_ids"]
            == .array([.string(a.id.uuidString), .string(b.id.uuidString)]))

        var rows = try await rowGroups(router)
        #expect(rows[a.id.uuidString] == .some(groupID))
        #expect(rows[b.id.uuidString] == .some(groupID))
        #expect(rows[manager.id.uuidString] == .some(nil))
        let listed = try await ok(router, "list-sessions")
        #expect(listed["groups"] == .array([.object([
            "id": .string(groupID), "name": .string("Release"), "origin": .string("manual"),
        ])]))

        let list = try await ok(router, "group-list")
        #expect(list["enabled"] == .bool(false))
        #expect(list["groups"]?.arrayValue?.first?.objectValue?["member_ids"]
            == .array([.string(a.id.uuidString), .string(b.id.uuidString)]))

        _ = try await ok(router, "group-rename", ["group_id": .string(groupID), "name": .string("Ship it")])
        let removed = try await ok(router, "group-remove", ["session_ids": .array([.string(a.id.uuidString)])])
        #expect(removed["removed"] == .array([.string(a.id.uuidString)]))
        rows = try await rowGroups(router)
        #expect(rows[a.id.uuidString] == .some(nil))

        let deleted = try await ok(router, "group-delete", ["group_id": .string(groupID)])
        #expect(deleted["ungrouped"] == .array([.string(b.id.uuidString)]))
        rows = try await rowGroups(router)
        #expect(rows.values.allSatisfy { $0 == nil })
        #expect(try await ok(router, "group-list")["groups"] == .array([]))
    }

    @Test @MainActor func refusalsAreInvalidParams() async throws {
        let appState = AppState()
        let manager = Session(name: "m", kind: .manager)
        appState.sessions = [manager]
        let router = router(appState, devRoot: try tempDevRoot())
        let groupID = try #require(
            try await ok(router, "group-create", ["name": .string("G")])["group"]?.objectValue?["id"]?.stringValue)

        let cases: [(String, [String: JSONValue])] = [
            ("group-create", ["name": .string("  ")]),
            ("group-create", [:]),
            ("group-rename", ["group_id": .string(UUID().uuidString), "name": .string("x")]),
            ("group-delete", ["group_id": .string("nope")]),
            ("group-add", ["group_id": .string(groupID), "session_ids": .array([.string(manager.id.uuidString)])]),
            ("group-add", ["group_id": .string(groupID), "session_ids": .array([.string(UUID().uuidString)])]),
            ("group-add", ["group_id": .string(groupID)]),
            ("group-remove", ["session_ids": .array([.string("x")])]),
        ]
        for (method, params) in cases {
            let response = await call(router, method, params)
            #expect(response.error?.code == RPCErrorCode.invalidParams, "\(method) \(params)")
        }
    }

    @Test @MainActor func withTheFlagOnListSessionsPlacesASpawnedSessionInItsParentsGroup() async throws {
        let appState = AppState()
        let manager = Session(name: "cascade #1808", kind: .manager)
        let coder = Session(name: "coder", kind: .work, parentSessionID: manager.id)
        appState.sessions = [manager, coder]
        let store = JSONStore.temporary()

        // Off: nothing is placed.
        var router = router(appState, store: store, devRoot: try tempDevRoot())
        var rows = try await rowGroups(router)
        #expect(rows[coder.id.uuidString] == .some(nil))
        #expect(store.data.sessionGroups == nil)

        router = self.router(appState, store: store, devRoot: try tempDevRoot(groupsOn: true))
        rows = try await rowGroups(router)
        let groupID = try #require(rows[coder.id.uuidString] ?? nil)
        #expect(rows[manager.id.uuidString] == .some(nil), "a Manager parent keeps its place")
        let list = try await ok(router, "group-list")
        #expect(list["enabled"] == .bool(true))
        let group = try #require(list["groups"]?.arrayValue?.first?.objectValue)
        #expect(group["id"] == .string(groupID))
        #expect(group["name"] == .string("cascade #1808"))
        #expect(group["origin"] == .string("parent"))
        #expect(group["parent_session_id"] == .string(manager.id.uuidString))
    }
}
