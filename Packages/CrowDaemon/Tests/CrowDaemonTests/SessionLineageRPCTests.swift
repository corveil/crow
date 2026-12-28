import CrowClaude
import CrowCore
import CrowEngine
import CrowGit
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// crow#1820: `new-session` records the session that ran it as the new
/// session's parent, and `list-sessions` reports it. A missing, stale or
/// unknown caller records none and never fails the create.
@Suite("Session lineage over RPC (crow#1820)")
struct SessionLineageRPCTests {

    private struct Harness {
        let appState: AppState
        let store: JSONStore
        let router: CommandRouter
        let parent: Session

        func create(_ params: [String: JSONValue]) async -> JSONRPCResponse {
            var all = params
            all["name"] = .string("child")
            return await router.handle(request: JSONRPCRequest(id: 1, method: "new-session", params: all))
        }

        func stored(_ response: JSONRPCResponse) -> Session? {
            let id = response.result?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:))
            return store.data.sessions.first { $0.id == id }
        }

        func row(_ id: String) async throws -> [String: JSONValue] {
            let list = await router.handle(request: JSONRPCRequest(id: 2, method: "list-sessions", params: [:]))
            let rows = try #require(list.result?["sessions"]?.arrayValue)
            return try #require(rows.compactMap(\.objectValue).first { $0["id"]?.stringValue == id })
        }
    }

    /// A dev root of its own with a default config, and an existing Manager to
    /// be the caller.
    @MainActor
    private func harness() throws -> Harness {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-1820-\(UUID().uuidString.prefix(8))").path
        try ConfigStore.saveConfig(AppConfig(), devRoot: root)
        let appState = AppState()
        appState.defaultAgentKind = .claudeCode
        let parent = Session(name: "Manager 2", kind: .manager)
        appState.sessions = [parent]
        let store = JSONStore.temporary()
        store.mutate { $0.sessions = [parent] }
        let router = makeCommandRouter(appState: appState, store: store, git: GitManager(), devRoot: root, cockpit: nil)
        return Harness(appState: appState, store: store, router: router, parent: parent)
    }

    @Test("an epic's cascade session is marked, and the sessions it starts are its children")
    func aCascadeAndItsTickets() async throws {
        let h = try await harness()
        let cascade = await h.create(["cascade": .bool(true), "from_session": .string(h.parent.id.uuidString)])
        let id = try #require(cascade.result?["session_id"]?.stringValue)
        #expect(h.stored(cascade)?.isCascade == true)
        #expect(h.stored(cascade)?.isManager == false)
        #expect(try await h.row(id)["is_cascade"] == .bool(true))

        let ticket = await h.create(["from_session": .string(id)])
        let row = try await h.row(try #require(ticket.result?["session_id"]?.stringValue))
        #expect(row["parent_session_id"]?.stringValue == id)
        #expect(row["is_cascade"] == .bool(false))

        #expect(await h.create(["cascade": .bool(true), "explore": .bool(true)]).error != nil)
        #expect(await h.create(["cascade": .bool(true), "kind": .string("manager")]).error != nil)
    }

    @Test("the calling session becomes the parent, stored and listed")
    func callerBecomesParent() async throws {
        let h = try await harness()
        let created = await h.create(["from_session": .string(h.parent.id.uuidString)])
        #expect(created.error == nil)
        #expect(h.stored(created)?.parentSessionID == h.parent.id)
        let id = try #require(created.result?["session_id"]?.stringValue)
        #expect(try await h.row(id)["parent_session_id"] == .string(h.parent.id.uuidString))
        // The parent itself was made by the operator: it has none.
        #expect(try await h.row(h.parent.id.uuidString)["parent_session_id"] == .null)
    }

    @Test("no caller, an unknown one or a stale value records none, and the create still works")
    func noUsableCallerRecordsNone() async throws {
        let h = try await harness()
        for params: [String: JSONValue] in [
            [:],
            ["from_session": .string(UUID().uuidString)],
            ["from_session": .string("not-a-uuid")],
            ["from_session": .string("")],
            ["from_session": .int(7)],
        ] {
            let created = await h.create(params)
            #expect(created.error == nil, "\(params)")
            let child = try #require(h.stored(created), "\(params)")
            #expect(child.parentSessionID == nil, "\(params)")
        }
    }

    @Test("start-work takes its caller from from_session, and a stale one as none")
    func startWorkCaller() throws {
        let url = "https://github.com/acme/api/issues/45"
        let caller = UUID()
        let request = try startWorkRequest(["url": .string(url), "from_session": .string(caller.uuidString)])
        #expect(request.callerSessionID == caller)
        #expect(try startWorkRequest(["url": .string(url)]).callerSessionID == nil)
        #expect(try startWorkRequest(["url": .string(url), "from_session": .string("stale")]).callerSessionID == nil)
    }
}
