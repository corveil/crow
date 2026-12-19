import CrowCore
import Foundation
import Testing

@testable import CrowIPC

/// `retry_auto_merge` (CROW-1793): the RPC it calls, the refusals made before
/// crowd, scope filtering, and the caller reaching crowd as `mcp_origin`. The
/// guards that run in crowd are tested in CrowEngine's `MCPRetryAutoMergeTests`.
@Suite("MCP retry_auto_merge (CROW-1793)")
struct MCPAutoMergeRetryTests {

    static let sessionID = "5B05B4BD-468A-45C2-BAC8-63705365D5A7"
    static let caller = MCPCaller(
        kind: .oauth, credentialID: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!,
        tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd1234")

    private func run(
        _ arguments: [String: JSONValue], reply: [String: JSONValue] = [:]
    ) async throws -> (RetryInvokeRecorder, JSONValue) {
        let recorder = RetryInvokeRecorder(reply: reply)
        let result = try await MCPToolCatalog.retryAutoMerge.run(arguments, recorder.invoke, caller: Self.caller)
        return (recorder, result)
    }

    @Test("Calls retry-auto-merge with the session and the caller, and nothing else")
    func callsTheRPC() async throws {
        let state: JSONValue = .object([
            "phase": .string("enabled"), "reason": .string("already-enabled"),
            "message": .string("Auto-merge is enabled."), "permanent": .bool(false),
        ])
        let (recorder, result) = try await run(
            ["session_id": .string(Self.sessionID.lowercased())],
            reply: [
                "ok": .bool(true), "session_id": .string(Self.sessionID),
                "pr_url": .string("https://github.com/o/r/pull/1"),
                "cleared": .array([.string("permanent-skip:direct-merge-failed")]),
                "dispatch": .string("enable"), "auto_merge_state": state, "internal": .string("x"),
            ])
        let (method, params) = try #require(recorder.calls.first)
        #expect(recorder.calls.count == 1)
        #expect(method == "retry-auto-merge")
        #expect(Set(params.keys) == ["session_id", "mcp_origin"])
        #expect(params["session_id"] == .string(Self.sessionID), "canonical upper-case UUID")
        #expect(try MCPWriteOrigin.from(params: params) == MCPWriteOrigin(caller: Self.caller, tool: "retry_auto_merge"))
        let out = try #require(result.objectValue)
        #expect(out["dispatch"] == .string("enable"))
        #expect(out["auto_merge_state"] == state)
        #expect(out["cleared"] == .array([.string("permanent-skip:direct-merge-failed")]))
        #expect(out["internal"] == nil)
        #expect(out["ok"] == nil)
    }

    @Test("A missing or malformed session id, or the primary Manager, never reaches crowd",
          arguments: [
            [:],
            ["session_id": JSONValue.string("crow-1793")],
            ["session_id": JSONValue.string("00000000-0000-0000-0000-000000000000")],
          ] as [[String: JSONValue]])
    func refusedBeforeCrowd(_ arguments: [String: JSONValue]) async throws {
        let recorder = RetryInvokeRecorder(reply: [:])
        await #expect(throws: MCPToolInputError.self) {
            _ = try await MCPToolCatalog.retryAutoMerge.run(arguments, recorder.invoke, caller: Self.caller)
        }
        #expect(recorder.calls.isEmpty)
    }

    @Test("The schema takes only a session id")
    func schema() {
        let schema = MCPToolCatalog.retryAutoMerge.inputSchema.objectValue
        #expect(schema?["properties"]?.objectValue?.keys.sorted() == ["session_id"])
        #expect(schema?["required"] == .array([.string("session_id")]))
        #expect(schema?["additionalProperties"] == .bool(false))
        #expect(MCPToolCatalog.retryAutoMerge.description.contains("auto_merge_stuck"))
    }

    @Test("Only sessions:status lists retry_auto_merge, and a call without it never reaches crowd")
    func scopeFiltering() async throws {
        #expect(MCPToolCatalog.retryAutoMerge.scope == .sessionsStatus)
        let others = Set(MCPScope.allCases).subtracting([.sessionsStatus])
        #expect(!MCPToolCatalog.tools(for: others).map(\.name).contains("retry_auto_merge"))
        #expect(MCPToolCatalog.tools(for: MCPScope.stdioDefault).map(\.name).contains("retry_auto_merge"))

        let server = MCPServer(serverVersion: "test")
        let recorder = RetryInvokeRecorder(reply: [:])
        let called = await server.handle(
            MCPRequest(id: .number(1), method: "tools/call", params: [
                "name": .string("retry_auto_merge"),
                "arguments": .object(["session_id": .string(Self.sessionID)]),
            ]),
            scopes: others, invoke: recorder.invoke)
        guard case .reply(let refused) = called, case .error(_, let message, _) = refused.payload else {
            Issue.record("expected a protocol error, got \(called)"); return
        }
        #expect(message.contains("Unknown tool"))
        #expect(recorder.calls.isEmpty, "a token without sessions:status never reaches retry-auto-merge")
    }

    @Test("A crowd refusal comes back as isError with crowd's message")
    func rpcErrorIsToolError() async throws {
        let server = MCPServer(serverVersion: "test")
        let outcome = await server.handle(
            MCPRequest(id: .number(1), method: "tools/call", params: [
                "name": .string("retry_auto_merge"),
                "arguments": .object(["session_id": .string(Self.sessionID)]),
            ]),
            scopes: [.sessionsStatus], caller: Self.caller,
            invoke: { _, _ in throw RetryRefused(message: "Crow is mid-attempt on this PR's auto-merge right now.") })
        guard case .reply(let response) = outcome, case .result(let result) = response.payload else {
            Issue.record("expected a tool result, got \(outcome)"); return
        }
        #expect(result["isError"] == .bool(true))
        let text = result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue ?? ""
        #expect(text.contains("mid-attempt"))
    }
}

private struct RetryRefused: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class RetryInvokeRecorder: @unchecked Sendable {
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
