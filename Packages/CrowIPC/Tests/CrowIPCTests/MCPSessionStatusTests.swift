import CrowCore
import Foundation
import Testing

@testable import CrowIPC

/// `set_session_status` (CROW-1564): which RPC each status maps to, the
/// refusals, scope filtering, and the caller reaching crowd as `mcp_origin`.
/// The guards that run in crowd are tested in CrowEngine's
/// `MCPSetSessionStatusTests`.
@Suite("MCP set_session_status (CROW-1564)")
struct MCPSessionStatusTests {

    static let sessionID = "5B05B4BD-468A-45C2-BAC8-63705365D5A7"
    static let caller = MCPCaller(
        kind: .oauth, credentialID: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!,
        tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd1234")
    static let origin = MCPWriteOrigin(caller: caller, tool: "set_session_status")

    private func run(
        _ arguments: [String: JSONValue], reply: [String: JSONValue] = [:]
    ) async throws -> (StatusInvokeRecorder, JSONValue) {
        let recorder = StatusInvokeRecorder(reply: reply)
        let result = try await MCPToolCatalog.setSessionStatus.run(arguments, recorder.invoke, caller: Self.caller)
        return (recorder, result)
    }

    // MARK: - Status → RPC

    @Test("active and paused call set-status with the session, the status and the caller, and nothing else",
          arguments: ["active", "paused"])
    func plainStatuses(_ status: String) async throws {
        let (recorder, result) = try await run(
            ["session_id": .string(Self.sessionID.lowercased()), "status": .string(status)],
            reply: ["session_id": .string(Self.sessionID), "status": .string(status), "internal": .string("x")])
        let (method, params) = try #require(recorder.calls.first)
        #expect(recorder.calls.count == 1)
        #expect(method == "set-status")
        #expect(Set(params.keys) == ["session_id", "status", "mcp_origin"])
        #expect(params["session_id"] == .string(Self.sessionID), "canonical upper-case UUID")
        #expect(params["status"] == .string(status))
        #expect(try MCPWriteOrigin.from(params: params) == Self.origin)
        #expect(result.objectValue?["status"] == .string(status))
        #expect(result.objectValue?["internal"] == nil)
        #expect(result.objectValue?["ticket_moved"] == .bool(false))
    }

    @Test("move_ticket false is the same as leaving it out",
          arguments: [JSONValue.bool(false), .null])
    func moveTicketFalse(_ moveTicket: JSONValue) async throws {
        let (recorder, _) = try await run([
            "session_id": .string(Self.sessionID), "status": .string("paused"), "move_ticket": moveTicket,
        ])
        #expect(recorder.calls.first?.0 == "set-status")
    }

    @Test("inReview without move_ticket calls set-status: only the Crow session moves")
    func inReviewWithoutTicket() async throws {
        for arguments: [String: JSONValue] in [
            ["session_id": .string(Self.sessionID), "status": .string("inReview")],
            ["session_id": .string(Self.sessionID), "status": .string("inReview"), "move_ticket": .bool(false)],
        ] {
            let (recorder, result) = try await run(arguments, reply: ["status": .string("inReview")])
            let (method, params) = try #require(recorder.calls.first)
            #expect(method == "set-status")
            #expect(params["status"] == .string("inReview"))
            #expect(result.objectValue?["ticket_moved"] == .bool(false))
        }
    }

    @Test("inReview with move_ticket calls mark-in-review with the session and the caller only")
    func inReviewMovesTicket() async throws {
        let (recorder, result) = try await run(
            ["session_id": .string(Self.sessionID), "status": .string("inReview"), "move_ticket": .bool(true)],
            reply: ["session_id": .string(Self.sessionID), "status": .string("inReview")])
        let (method, params) = try #require(recorder.calls.first)
        #expect(method == "mark-in-review")
        #expect(Set(params.keys) == ["session_id", "mcp_origin"])
        #expect(try MCPWriteOrigin.from(params: params) == Self.origin)
        #expect(result.objectValue?["ticket_moved"] == .bool(true))
    }

    @Test("A mark-in-review warning comes back, and ticket_moved is false")
    func inReviewWarning() async throws {
        let warning = "Session moved to In Review, but the ticket did not: no In Review status is available."
        let (_, result) = try await run(
            ["session_id": .string(Self.sessionID), "status": .string("inReview"), "move_ticket": .bool(true)],
            reply: ["session_id": .string(Self.sessionID), "status": .string("inReview"), "warning": .string(warning)])
        #expect(result.objectValue?["warning"] == .string(warning))
        #expect(result.objectValue?["ticket_moved"] == .bool(false))
    }

    // MARK: - Refusals

    private func expectRefused(
        _ arguments: [String: JSONValue], containing needle: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        let recorder = StatusInvokeRecorder(reply: [:])
        do {
            _ = try await MCPToolCatalog.setSessionStatus.run(arguments, recorder.invoke, caller: Self.caller)
            Issue.record("expected a refusal containing \"\(needle)\"", sourceLocation: sourceLocation)
        } catch let error as MCPToolInputError {
            #expect(error.message.contains(needle), "\(error.message)", sourceLocation: sourceLocation)
        } catch {
            Issue.record("expected MCPToolInputError, got \(error)", sourceLocation: sourceLocation)
        }
        #expect(recorder.calls.isEmpty, "a refused call never reaches crowd", sourceLocation: sourceLocation)
    }

    @Test("completed and archived are refused: they schedule a deletion", arguments: ["completed", "archived"])
    func refusesReaperStatuses(_ status: String) async {
        await expectRefused(["session_id": .string(Self.sessionID), "status": .string(status)],
                            containing: "can't set \(status)")
    }

    @Test("The primary Manager is refused")
    func refusesPrimaryManager() async {
        await expectRefused(
            ["session_id": .string("00000000-0000-0000-0000-000000000000"), "status": .string("paused")],
            containing: "primary Manager")
    }

    @Test("Bad input is refused before reaching crowd")
    func refusesBadInput() async {
        await expectRefused(["status": .string("paused")], containing: "session_id is required")
        await expectRefused(["session_id": .string("my-session"), "status": .string("paused")],
                            containing: "must be a UUID")
        await expectRefused(["session_id": .string(Self.sessionID)], containing: "status is required")
        await expectRefused(["session_id": .string(Self.sessionID), "status": .string("Paused")],
                            containing: "status must be active, paused or inReview")
        await expectRefused(["session_id": .string(Self.sessionID), "status": .int(1)],
                            containing: "status is required")
        await expectRefused(
            ["session_id": .string(Self.sessionID), "status": .string("inReview"), "move_ticket": .string("yes")],
            containing: "move_ticket must be true or false")
        await expectRefused(
            ["session_id": .string(Self.sessionID), "status": .string("paused"), "move_ticket": .bool(true)],
            containing: "move_ticket applies only to status inReview")
    }

    @Test("The schema offers only the three settable statuses")
    func schemaStatuses() {
        let status = MCPToolCatalog.setSessionStatus.inputSchema.objectValue?["properties"]?
            .objectValue?["status"]?.objectValue
        #expect(status?["enum"] == .array([.string("active"), .string("paused"), .string("inReview")]))
        #expect(MCPToolCatalog.setSessionStatus.description.contains("GitHub, GitLab or Jira"),
                "the description names the ticket side effect")
    }

    @Test("An RPC refusal comes back as isError with crowd's message")
    func rpcErrorIsToolError() async throws {
        let server = MCPServer(serverVersion: "test")
        let outcome = await server.handle(
            MCPRequest(id: .number(1), method: "tools/call", params: [
                "name": .string("set_session_status"),
                "arguments": .object(["session_id": .string(Self.sessionID), "status": .string("paused")]),
            ]),
            scopes: [.sessionsStatus], caller: Self.caller,
            invoke: { _, _ in throw StatusRefused(message: "The operator has blocked MCP writes to this session (x).") })
        guard case .reply(let response) = outcome, case .result(let result) = response.payload else {
            Issue.record("expected a tool result, got \(outcome)"); return
        }
        #expect(result["isError"] == .bool(true))
        let text = result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue ?? ""
        #expect(text.contains("blocked MCP writes"))
    }

    // MARK: - Scope

    @Test("Only sessions:status lists set_session_status, and a call without it never reaches crowd")
    func scopeFiltering() async throws {
        // `retry_auto_merge` (CROW-1793) shares the scope; see MCPAutoMergeRetryTests.
        #expect(MCPToolCatalog.tools(for: [.sessionsStatus]).map(\.name) == ["set_session_status", "retry_auto_merge"])
        let others = Set(MCPScope.allCases).subtracting([.sessionsStatus])
        #expect(!MCPToolCatalog.tools(for: others).map(\.name).contains("set_session_status"))

        let server = MCPServer(serverVersion: "test")
        let recorder = StatusInvokeRecorder(reply: [:])
        let listed = await server.handle(
            MCPRequest(id: .number(1), method: "tools/list", params: [:]),
            scopes: [.sessionsRead], invoke: recorder.invoke)
        guard case .reply(let response) = listed, case .result(let list) = response.payload else {
            Issue.record("expected tools/list result"); return
        }
        let names = (list["tools"]?.arrayValue ?? []).compactMap { $0.objectValue?["name"]?.stringValue }
        #expect(!names.contains("set_session_status"))

        let called = await server.handle(
            MCPRequest(id: .number(2), method: "tools/call", params: [
                "name": .string("set_session_status"),
                "arguments": .object(["session_id": .string(Self.sessionID), "status": .string("paused")]),
            ]),
            scopes: others, invoke: recorder.invoke)
        guard case .reply(let refused) = called, case .error(_, let message, _) = refused.payload else {
            Issue.record("expected a protocol error, got \(called)"); return
        }
        #expect(message.contains("Unknown tool"))
        #expect(recorder.calls.isEmpty, "a token without sessions:status never reaches set-status")
    }

    @Test("crow mcp serve's default scopes include set_session_status")
    func servedOverStdioByDefault() {
        #expect(MCPToolCatalog.tools(for: MCPScope.stdioDefault).map(\.name).contains("set_session_status"))
    }
}

private struct StatusRefused: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Records every daemon call a tool makes, and answers with a canned result.
private final class StatusInvokeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(String, [String: JSONValue])] = []
    let reply: [String: JSONValue]

    init(reply: [String: JSONValue]) { self.reply = reply }

    var calls: [(String, [String: JSONValue])] { lock.withLock { _calls } }

    var invoke: MCPInvoke {
        { [self] method, params in
            lock.withLock { _calls.append((method, params)) }
            return reply
        }
    }
}
