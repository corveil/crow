import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// crowd's half of `set_merge_setting`: `EngineMCPGuard.setMergeSetting` with a
/// stub in place of the setter, so no provider is reached.
@Suite("MCP set_merge_setting in crowd")
@MainActor
struct MCPMergeSettingGuardTests {
    static let pr = "https://github.com/acme/widgets/pull/7"
    static let oauth = MCPCaller(
        kind: .oauth, credentialID: UUID(), tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd1234")

    final class Applied: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(UUID, SessionAutonomy, UUID?)] = []
        var calls: [(UUID, SessionAutonomy, UUID?)] { lock.withLock { _calls } }
        func add(_ call: (UUID, SessionAutonomy, UUID?)) { lock.withLock { _calls.append(call) } }
    }

    private func state(_ sessions: [Session], pr: String? = pr, asked: String? = nil) -> AppState {
        let appState = AppState()
        appState.sessions = sessions
        for session in sessions {
            if let pr {
                appState.links[session.id] = [
                    SessionLink(sessionID: session.id, label: "PR", url: pr, linkType: .pr)]
            }
            if let asked {
                appState.mergeAsks[session.id] = MergeAsk(message: "Approved.", prURL: asked, prNumber: 7, since: Date())
            }
        }
        return appState
    }

    private func call(
        _ id: UUID, _ setting: String = "ship", _ more: [String: JSONValue] = [:], in appState: AppState,
        caller: MCPCaller = oauth, limiter: MCPRateLimiter = MCPRateLimiter(), applied: Applied = Applied()
    ) async throws -> [String: JSONValue] {
        let params: [String: JSONValue] = ["session_id": .string(id.uuidString), "autonomy": .string(setting)]
        return try await EngineMCPGuard.setMergeSetting(
            origin: MCPWriteOrigin(caller: caller, tool: "set_merge_setting"),
            params: params.merging(more) { $1 }, appState: appState, limiter: limiter,
            apply: {
                applied.add(($0, $1, $2))
                return ["ok": .bool(true), "previous_autonomy": .string("ask")]
            })
    }

    @Test func shipAnswersAPendingMergeAsk() async throws {
        let session = Session(name: "work"), applied = Applied()
        let appState = state([session], asked: Self.pr)
        let result = try await call(session.id, in: appState, applied: applied)
        #expect(applied.calls.map(\.0) == [session.id])
        #expect(applied.calls.map(\.1) == [.ship])
        #expect(result["pr_url"] == .string(Self.pr))
        #expect(result["answered_merge_ask"] == .bool(true))
        #expect(try await call(session.id, "hold", in: appState)["answered_merge_ask"] == .bool(true))
        #expect(try await call(session.id, "ask", in: appState)["answered_merge_ask"] == .bool(false))
        let none = try await call(session.id, in: state([session]))
        #expect(none["answered_merge_ask"] == .bool(false))
    }

    @Test func aDifferentPRIsRefused() async throws {
        let session = Session(name: "work")
        for same in [Self.pr, Self.pr + "/files", Self.pr.replacingOccurrences(of: "acme", with: "Acme")] {
            let applied = Applied()
            _ = try await call(session.id, "ship", ["pr_url": .string(same)], in: state([session]), applied: applied)
            #expect(applied.calls.count == 1, "\(same)")
        }
        for (wanted, linked) in [("https://github.com/acme/widgets/pull/70", Self.pr), (Self.pr, nil)] as [(String, String?)] {
            let applied = Applied()
            await #expect(throws: EngineMCPGuard.Refusal.self) {
                _ = try await call(
                    session.id, "ship", ["pr_url": .string(wanted)], in: state([session], pr: linked), applied: applied)
            }
            #expect(applied.calls.isEmpty)
        }
    }

    @Test func blockedClosedPrimaryAndUnknownSessionsAreRefused() async {
        var blocked = Session(name: "blocked")
        blocked.mcpWritesBlocked = true
        let done = Session(name: "done", status: .completed)
        let primary = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager)
        for id in [blocked.id, done.id, primary.id, UUID()] {
            let applied = Applied()
            await #expect(throws: (any Error).self) {
                _ = try await call(id, in: state([blocked, done, primary]), applied: applied)
            }
            #expect(applied.calls.isEmpty)
        }
    }

    @Test func aManagerWithAPRPasses() async throws {
        let manager = Session(name: "Manager 2", kind: .manager), applied = Applied()
        _ = try await call(manager.id, in: state([manager]), applied: applied)
        #expect(applied.calls.count == 1)
    }

    /// The setter refuses a session that loosens its own setting, by this
    /// caller. A param can't claim to be another session, or none.
    @Test func theCallingSessionComesFromTheTransport() async throws {
        let session = Session(name: "work"), applied = Applied()
        let stdio = MCPCaller.stdio(session: session.id)
        let claim: [String: JSONValue] = ["from_session": .string(UUID().uuidString)]
        _ = try await call(session.id, "ship", claim, in: state([session]), caller: stdio, applied: applied)
        _ = try await call(session.id, "ship", claim, in: state([session]), applied: applied)
        #expect(applied.calls.map(\.2) == [session.id, nil])
    }

    @Test func anUnknownSettingIsRefused() async {
        let session = Session(name: "work"), applied = Applied()
        for word in ["clear", "send", ""] {
            await #expect(throws: (any Error).self) {
                _ = try await call(session.id, word, in: state([session]), applied: applied)
            }
        }
        #expect(applied.calls.isEmpty)
    }

    @Test func itIsRateLimited() async throws {
        let session = Session(name: "work"), applied = Applied(), limiter = MCPRateLimiter()
        let appState = state([session])
        for _ in 0..<6 { _ = try await call(session.id, in: appState, limiter: limiter, applied: applied) }
        await #expect(throws: (any Error).self) {
            _ = try await call(session.id, in: appState, limiter: limiter, applied: applied)
        }
        #expect(applied.calls.count == 6)
    }
}
