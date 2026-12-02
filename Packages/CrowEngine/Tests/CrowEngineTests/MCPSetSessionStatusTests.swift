import Foundation
import Testing
import CrowCore
import CrowIPC
@testable import CrowEngine

/// crowd's half of MCP `set_session_status` (CROW-1564): `set-status` and
/// `mark-in-review` with an `mcp_origin` run the ADR 0019 CROW-1561 guards
/// before the RPC's own write. The write is stubbed; the daemon passes its
/// ordinary handler body as `apply`.
@Suite("MCP set_session_status in crowd (CROW-1564)")
@MainActor
struct MCPSetSessionStatusTests {

    /// What `apply` saw, for asserting the write happened (or didn't).
    final class Writes: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(UUID, SessionStatus)] = []
        var calls: [(UUID, SessionStatus)] { lock.withLock { _calls } }
        func record(_ id: UUID, _ status: SessionStatus) { lock.withLock { _calls.append((id, status)) } }
    }

    static let caller = MCPCaller(
        kind: .oauth, credentialID: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!,
        tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd1234")
    static let origin = MCPWriteOrigin(caller: caller, tool: "set_session_status")

    private func appState(_ sessions: [Session]) -> AppState {
        let appState = AppState()
        appState.sessions = sessions
        return appState
    }

    private func call(
        _ appState: AppState, rpc: String = "set-status", session: UUID, status: String? = "paused",
        writes: Writes, warning: String? = nil, failure: (any Error)? = nil
    ) async throws -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "session_id": .string(session.uuidString),
            MCPWriteOrigin.paramKey: Self.origin.json,
        ]
        if let status { params["status"] = .string(status) }
        return try await EngineMCPGuard.setSessionStatus(
            origin: Self.origin, rpc: rpc, params: params, appState: appState, limiter: MCPRateLimiter(),
            apply: { id, status in
                if let failure { throw failure }
                writes.record(id, status)
                var out: [String: JSONValue] = ["session_id": .string(id.uuidString), "status": .string(status.rawValue)]
                if let warning { out["warning"] = .string(warning) }
                return out
            })
    }

    private func expectRefused(
        _ appState: AppState, rpc: String = "set-status", session: UUID, status: String? = "paused",
        containing needle: String, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        let writes = Writes()
        do {
            _ = try await call(appState, rpc: rpc, session: session, status: status, writes: writes)
            Issue.record("expected a refusal containing \"\(needle)\"", sourceLocation: sourceLocation)
        } catch {
            #expect(error.localizedDescription.contains(needle),
                    "\(error.localizedDescription)", sourceLocation: sourceLocation)
        }
        #expect(writes.calls.isEmpty, "nothing is written", sourceLocation: sourceLocation)
    }

    // MARK: - Applied

    @Test("set-status applies active, paused and inReview to a work session",
          arguments: [SessionStatus.active, .paused, .inReview])
    func appliesSettableStatuses(_ status: SessionStatus) async throws {
        let session = Session(name: "work", kind: .work, agentKind: .claudeCode)
        let writes = Writes()
        let result = try await call(appState([session]), session: session.id, status: status.rawValue, writes: writes)
        #expect(writes.calls.count == 1)
        #expect(writes.calls.first?.0 == session.id)
        #expect(writes.calls.first?.1 == status)
        #expect(result["status"] == .string(status.rawValue))
    }

    @Test("mark-in-review means inReview, whatever status param it carries, and passes the warning back")
    func markInReviewIsInReview() async throws {
        let session = Session(name: "work", kind: .work, agentKind: .claudeCode)
        let writes = Writes()
        let result = try await call(
            appState([session]), rpc: "mark-in-review", session: session.id, status: "completed",
            writes: writes, warning: "ticket did not move")
        #expect(writes.calls.first?.1 == .inReview)
        #expect(result["warning"] == .string("ticket did not move"))
    }

    @Test("Review and job sessions can be moved too: only Managers have no board status")
    func otherKinds() async throws {
        for kind in [SessionKind.review, .job] {
            let session = Session(name: "s", kind: kind, agentKind: .claudeCode)
            let writes = Writes()
            _ = try await call(appState([session]), session: session.id, writes: writes)
            #expect(writes.calls.count == 1, "\(kind)")
        }
    }

    // MARK: - Refusals

    @Test("completed and archived are refused, on both RPCs' MCP paths", arguments: ["completed", "archived"])
    func refusesReaperStatuses(_ status: String) async {
        let session = Session(name: "work", kind: .work, agentKind: .claudeCode)
        await expectRefused(appState([session]), session: session.id, status: status, containing: "can't set \(status)")
    }

    @Test("An unknown or missing status is refused")
    func refusesUnknownStatus() async {
        let session = Session(name: "work", kind: .work, agentKind: .claudeCode)
        await expectRefused(appState([session]), session: session.id, status: "done", containing: "status must be")
        await expectRefused(appState([session]), session: session.id, status: nil, containing: "status must be")
    }

    @Test("The primary Manager is refused")
    func refusesPrimary() async {
        let primary = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager, agentKind: .claudeCode)
        await expectRefused(appState([primary]), session: primary.id, containing: "primary Manager")
        await expectRefused(appState([primary]), rpc: "mark-in-review", session: primary.id, containing: "primary Manager")
    }

    @Test("Every Manager is refused, not only the primary")
    func refusesExtraManagers() async {
        let extra = Session(name: "Manager 2", kind: .manager, agentKind: .claudeCode)
        await expectRefused(appState([extra]), session: extra.id, containing: "can't change a Manager session")
        await expectRefused(appState([extra]), rpc: "mark-in-review", session: extra.id,
                            containing: "can't change a Manager session")
    }

    @Test("A session the operator blocked from MCP writes is refused")
    func refusesBlocked() async {
        var session = Session(name: "secret", kind: .work, agentKind: .claudeCode)
        session.mcpWritesBlocked = true
        await expectRefused(appState([session]), session: session.id, containing: "blocked MCP writes")
        await expectRefused(appState([session]), rpc: "mark-in-review", session: session.id,
                            status: nil, containing: "blocked MCP writes")
    }

    @Test("A session that doesn't exist is refused")
    func refusesMissing() async {
        await expectRefused(appState([]), session: UUID(), containing: "Session not found")
    }

    @Test("An error from the write itself reaches the caller unchanged")
    func applyErrorPassesThrough() async {
        struct ProviderDown: Error, LocalizedError { var errorDescription: String? { "gh: project scope missing" } }
        let session = Session(name: "work", kind: .work, agentKind: .claudeCode)
        do {
            _ = try await call(appState([session]), rpc: "mark-in-review", session: session.id,
                               writes: Writes(), failure: ProviderDown())
            Issue.record("expected the provider error")
        } catch {
            #expect(error.localizedDescription == "gh: project scope missing")
        }
    }
}
