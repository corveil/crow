import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// `set-autonomy` (crow#1817): a session may set its own mode only to
/// full-stop. Loosening it is the operator's call (the session menu, or a
/// Manager). The CLI names its `$CROW_SESSION_ID` as `from_session`.
@Suite("set-autonomy refuses a session loosening its own mode (crow#1817)")
@MainActor
struct AutonomyRPCHandlerTests {
    struct Fixture {
        let appState: AppState
        let session: Session
        let handlers: [String: CommandRouter.Handler]

        func setAutonomy(_ mode: String?, from caller: UUID?) async throws -> [String: JSONValue] {
            var params: [String: JSONValue] = [
                "session_id": .string(session.id.uuidString),
                "autonomy": mode.map { .string($0) } ?? .null,
            ]
            if let caller { params["from_session"] = .string(caller.uuidString) }
            return try await handlers["set-autonomy"]!(params)
        }

        @MainActor var stored: SessionAutonomy? { appState.sessions.first { $0.id == session.id }?.autonomy }
    }

    func fixture(autonomy: SessionAutonomy? = .stop) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("autonomy-rpc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let session = Session(name: "feature/x", kind: .work, autonomy: autonomy)
        let appState = AppState()
        appState.sessions = [session]
        let store = JSONStore.temporary()
        store.mutate { $0.sessions = [session] }
        let handlers = makeAutonomyHandlers(
            appState: appState, sessionService: SessionService(store: store, appState: appState),
            tracker: nil, devRoot: dir.path)
        return Fixture(appState: appState, session: session, handlers: handlers)
    }

    @Test(arguments: ["send", nil] as [String?])
    func aSessionCannotLoosenItsOwnMode(_ mode: String?) async throws {
        let f = try fixture()
        do {
            _ = try await f.setAutonomy(mode, from: f.session.id)
            Issue.record("a session loosened its own mode")
        } catch DaemonRPCError.applicationError(let message) {
            #expect(message.contains("can't change its own merge mode"))
            #expect(!message.contains("crow set-autonomy"), "names no way round it")
        }
        #expect(f.stored == .stop)
    }

    @Test func aSessionMayTightenItsOwnModeToFullStop() async throws {
        let f = try fixture(autonomy: .send)
        let body = try await f.setAutonomy("stop", from: f.session.id)
        #expect(body["ok"] == .bool(true))
        #expect(f.stored == .stop)
    }

    @Test func theOperatorAndAManagerSetItFreely() async throws {
        let f = try fixture()
        _ = try await f.setAutonomy("send", from: nil)
        #expect(f.stored == .send)
        _ = try await f.setAutonomy("stop", from: UUID())
        _ = try await f.setAutonomy("send", from: UUID())
        #expect(f.stored == .send)
    }
}
