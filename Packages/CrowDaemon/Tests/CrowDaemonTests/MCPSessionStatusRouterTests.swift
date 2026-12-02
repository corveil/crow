import Foundation
import Testing
import CrowCore
import CrowEngine
import CrowGit
import CrowIPC
import CrowPersistence
import CrowProvider
@testable import CrowDaemon

/// The daemon's half of MCP `set_session_status` (CROW-1564): `set-status` and
/// `mark-in-review` with an `mcp_origin` go through
/// `EngineMCPGuard.setSessionStatus` before their ordinary write. The guards
/// themselves are covered by CrowEngine's `MCPSetSessionStatusTests`; these pin
/// that the router actually takes that path, and that a local call without an
/// origin keeps its old behavior.
@Suite("MCP set_session_status through the daemon router (CROW-1564)")
struct MCPSessionStatusRouterTests {

    private struct NoShell: ShellRunner {
        func run(args: [String], env: [String: String], cwd: String?) async throws -> String { "" }
    }

    static let origin = MCPWriteOrigin(
        caller: MCPCaller(kind: .oauth, credentialID: UUID(), tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd"),
        tool: "set_session_status")

    @MainActor
    private func router(_ sessions: [Session]) -> (CommandRouter, AppState) {
        let appState = AppState()
        let store = JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crowd-mcp-status-\(UUID().uuidString)"))
        appState.sessions = sessions
        store.mutate { $0.sessions = sessions }
        let tracker = IssueTracker(
            appState: appState, providerManager: ProviderManager(shellRunner: NoShell()), store: store)
        let router = makeCommandRouter(
            appState: appState, store: store, git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil, tracker: tracker)
        return (router, appState)
    }

    private func params(_ session: Session, status: String?, origin: Bool = true) -> [String: JSONValue] {
        var p: [String: JSONValue] = ["session_id": .string(session.id.uuidString)]
        if let status { p["status"] = .string(status) }
        if origin { p[MCPWriteOrigin.paramKey] = Self.origin.json }
        return p
    }

    @Test @MainActor func mcpSetStatusAppliesPaused() async {
        let session = Session(name: "work", kind: .work, agentKind: .claudeCode)
        let (router, appState) = router([session])
        let resp = await router.handle(request: JSONRPCRequest(
            id: 1, method: "set-status", params: params(session, status: "paused")))
        #expect(resp.error == nil)
        #expect(appState.sessions.first?.status == .paused)
    }

    @Test @MainActor func mcpSetStatusRefusesCompletedButLocalCallStillCan() async {
        let session = Session(name: "work", kind: .work, agentKind: .claudeCode)
        let (router, appState) = router([session])
        let refused = await router.handle(request: JSONRPCRequest(
            id: 1, method: "set-status", params: params(session, status: "completed")))
        #expect(refused.error?.code == RPCErrorCode.applicationError)
        #expect(appState.sessions.first?.status == .active, "nothing written")

        let local = await router.handle(request: JSONRPCRequest(
            id: 2, method: "set-status", params: params(session, status: "completed", origin: false)))
        #expect(local.error == nil, "crow set-status keeps every status")
        #expect(appState.sessions.first?.status == .completed)
    }

    @Test @MainActor func mcpSetStatusRefusesManagersAndBlockedSessions() async {
        let manager = Session(name: "Manager 2", kind: .manager, agentKind: .claudeCode)
        var blocked = Session(name: "secret", kind: .work, agentKind: .claudeCode)
        blocked.mcpWritesBlocked = true
        let (router, appState) = router([manager, blocked])
        for session in [manager, blocked] {
            let resp = await router.handle(request: JSONRPCRequest(
                id: 1, method: "set-status", params: params(session, status: "paused")))
            #expect(resp.error?.code == RPCErrorCode.applicationError, "\(session.name)")
        }
        #expect(appState.sessions.allSatisfy { $0.status == .active })
    }

    @Test @MainActor func mcpMarkInReviewRefusesBlockedBeforeTheProvider() async {
        var blocked = Session(name: "secret", kind: .work, agentKind: .claudeCode)
        blocked.ticketURL = "https://github.com/corveil/crow/issues/1564"
        blocked.provider = .github
        blocked.mcpWritesBlocked = true
        let (router, appState) = router([blocked])
        let resp = await router.handle(request: JSONRPCRequest(
            id: 1, method: "mark-in-review", params: params(blocked, status: nil)))
        #expect(resp.error?.code == RPCErrorCode.applicationError)
        #expect(resp.error?.message.contains("blocked MCP writes") == true)
        #expect(appState.sessions.first?.status == .active)
    }

    @Test @MainActor func malformedOriginIsRefused() async {
        let session = Session(name: "work", kind: .work, agentKind: .claudeCode)
        let (router, appState) = router([session])
        for method in ["set-status", "mark-in-review"] {
            let resp = await router.handle(request: JSONRPCRequest(id: 1, method: method, params: [
                "session_id": .string(session.id.uuidString), "status": .string("paused"),
                MCPWriteOrigin.paramKey: .string("local"),
            ]))
            #expect(resp.error?.code == RPCErrorCode.invalidParams, "\(method)")
        }
        #expect(appState.sessions.first?.status == .active)
    }
}
