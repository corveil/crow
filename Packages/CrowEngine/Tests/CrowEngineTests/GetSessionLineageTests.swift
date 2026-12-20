import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowIPC
@testable import CrowEngine

/// `parent_session_id` on `get-session` (crow#1820), driven through the real
/// engine router: the stored parent as a UUID string, `null` when none was
/// recorded, and unchanged once the parent is gone.
@Suite("get-session parent_session_id (crow#1820)")
@MainActor
struct GetSessionLineageTests {

    private func makeRouter(_ appState: AppState) -> CommandRouter {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1820-get-session-\(UUID().uuidString)")
        let store = JSONStore(directory: tmp)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        return makeEngineRouter(EngineContext(
            appState: appState,
            store: store,
            sessionService: service,
            issueTracker: nil,
            telemetryPort: nil,
            devRoot: tmp.path,
            hostBridge: NoopHostBridge(),
            loadConfig: { nil },
            applyConfig: { _ in nil }
        ))
    }

    private func parent(_ router: CommandRouter, of id: UUID) async throws -> JSONValue? {
        let response = await router.handle(request: JSONRPCRequest(
            id: 1, method: "get-session", params: ["session_id": .string(id.uuidString)]))
        #expect(response.error == nil)
        return try #require(response.result)["parent_session_id"]
    }

    @Test("a recorded parent comes back as its UUID, and a session without one reads null")
    func getSessionReportsTheParent() async throws {
        let appState = AppState()
        let manager = Session(name: "Manager 2", kind: .manager)
        let child = Session(name: "child", parentSessionID: manager.id)
        appState.sessions = [manager, child]
        let router = makeRouter(appState)

        #expect(try await parent(router, of: child.id) == .string(manager.id.uuidString))
        // The key is always there: null, not missing, when no parent was recorded.
        #expect(try await parent(router, of: manager.id) == .null)
    }

    @Test("the parent stays on the child after the parent session is gone")
    func theParentOutlivesItsSession() async throws {
        let appState = AppState()
        let gone = UUID()
        let child = Session(name: "child", parentSessionID: gone)
        appState.sessions = [child]

        #expect(try await parent(makeRouter(appState), of: child.id) == .string(gone.uuidString))
    }
}
