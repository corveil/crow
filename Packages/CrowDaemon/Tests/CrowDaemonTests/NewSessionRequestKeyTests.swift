import CrowClaude
import CrowCore
import CrowEngine
import CrowGit
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// crow#1935: `new-session` with a `request_key` can be repeated after a lost
/// reply. The key alone finds the session, never the name.
@Suite("new-session request key (crow#1935)")
struct NewSessionRequestKeyTests {
    @MainActor
    private func harness(_ sessions: [Session] = []) throws -> (router: CommandRouter, store: JSONStore) {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-1935-\(UUID().uuidString.prefix(8))").path
        try ConfigStore.saveConfig(AppConfig(), devRoot: root)
        let appState = AppState()
        appState.defaultAgentKind = .claudeCode
        appState.sessions = sessions
        let store = JSONStore.temporary()
        store.mutate { $0.sessions = sessions }
        return (makeCommandRouter(appState: appState, store: store, git: GitManager(), devRoot: root, cockpit: nil), store)
    }

    private func create(_ router: CommandRouter, key: JSONValue?, name: String = "api-1") async -> JSONRPCResponse {
        var params: [String: JSONValue] = ["name": .string(name)]
        params["request_key"] = key
        return await router.handle(request: JSONRPCRequest(id: 1, method: "new-session", params: params))
    }

    @Test("the same key returns the session it created, with the same reply")
    func sameKeySameSession() async throws {
        let h = try await harness()
        let key = JSONValue.string(UUID().uuidString)
        let first = await create(h.router, key: key)
        let second = await create(h.router, key: key)
        #expect(first.error == nil)
        #expect(first.result?["session_id"] != nil)
        #expect(second.result == first.result)
        #expect(h.store.data.sessions.count == 1)
    }

    @Test("two requests at once with one key create one session")
    func concurrentRequestsCreateOne() async throws {
        let h = try await harness()
        let key = JSONValue.string(UUID().uuidString)
        async let a = create(h.router, key: key)
        async let b = create(h.router, key: key)
        let (first, second) = await (a, b)
        #expect(first.result?["session_id"] == second.result?["session_id"])
        #expect(h.store.data.sessions.count == 1)
    }

    @Test("the key still finds the session after crowd restarts")
    func keySurvivesARestart() async throws {
        let before = try await harness()
        let key = JSONValue.string(UUID().uuidString)
        let first = await create(before.router, key: key)
        let data = try JSONEncoder().encode(before.store.data.sessions)
        let after = try await harness(try JSONDecoder().decode([Session].self, from: data))
        let second = await create(after.router, key: key)
        #expect(second.result?["session_id"] == first.result?["session_id"])
        #expect(after.store.data.sessions.count == 1)
    }

    @Test("a session with the same name and another key, or none, is never returned")
    func aSameNamedSessionIsNotAdopted() async throws {
        let h = try await harness([Session(name: "api-1"), Session(name: "api-1", creationKey: UUID())])
        let taken = Set(h.store.data.sessions.map(\.id.uuidString))
        let created = await create(h.router, key: .string(UUID().uuidString))
        let id = try #require(created.result?["session_id"]?.stringValue)
        #expect(!taken.contains(id))
        #expect(h.store.data.sessions.count == 3)
    }

    @Test("without a key each call creates a session, and a malformed key is refused")
    func noKeyAndBadKey() async throws {
        let h = try await harness()
        _ = await create(h.router, key: nil)
        _ = await create(h.router, key: nil)
        #expect(h.store.data.sessions.count == 2)
        for bad: JSONValue in [.string("not-a-uuid"), .string(""), .int(7)] {
            #expect(await create(h.router, key: bad).error != nil)
        }
        #expect(h.store.data.sessions.count == 2)
    }
}
