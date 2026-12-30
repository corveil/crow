import CrowCore
import Foundation
import Testing

@testable import CrowIPC

/// `set_merge_setting` as a tool: the RPC it calls, what it refuses before
/// crowd, and who may call it. crowd's guards are in CrowEngine's
/// `MCPMergeSettingGuardTests`.
@Suite("MCP set_merge_setting")
struct MCPMergeSettingTests {
    static let sessionID = "5B05B4BD-468A-45C2-BAC8-63705365D5A7"
    static let pr = "https://github.com/acme/widgets/pull/7"
    static let caller = MCPCaller(
        kind: .token, credentialID: UUID(), tokenID: UUID(), label: "bot", tokenPrefix: "AbCd1234")

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(String, [String: JSONValue])] = []
        var calls: [(String, [String: JSONValue])] { lock.withLock { _calls } }
        var invoke: MCPInvoke {
            { [self] method, params in
                lock.withLock { _calls.append((method, params)) }
                return [
                    "ok": .bool(true), "autonomy": .string("ship"), "previous_autonomy": .string("ask"),
                    "answered_merge_ask": .bool(true), "seed": .string("the contract"),
                ]
            }
        }
    }

    @Test func itCallsSetAutonomyAsTheCaller() async throws {
        let recorder = Recorder()
        let result = try await MCPToolCatalog.setMergeSetting.run([
            "session_id": .string(Self.sessionID.lowercased()), "setting": .string("ship"),
            "pr_url": .string(" \(Self.pr) "), "from_session": .string(UUID().uuidString),
        ], recorder.invoke, caller: Self.caller)
        let (method, params) = try #require(recorder.calls.first)
        #expect(recorder.calls.count == 1)
        #expect(method == "set-autonomy")
        #expect(Set(params.keys) == ["session_id", "autonomy", "pr_url", "mcp_origin"], "from_session isn't passed on")
        #expect(params["session_id"] == .string(Self.sessionID))
        #expect(params["autonomy"] == .string("ship"))
        #expect(params["pr_url"] == .string(Self.pr))
        #expect(try MCPWriteOrigin.from(params: params)
            == MCPWriteOrigin(caller: Self.caller, tool: "set_merge_setting"))
        let out = try #require(result.objectValue)
        #expect(out["answered_merge_ask"] == .bool(true))
        #expect(out["previous_autonomy"] == .string("ask"))
        #expect(out["seed"] == nil)
    }

    @Test("Bad arguments never reach crowd", arguments: [
        [:],
        ["session_id": .string(sessionID)],
        ["session_id": .string("crow-1"), "setting": .string("ship")],
        ["session_id": .string("00000000-0000-0000-0000-000000000000"), "setting": .string("ship")],
        ["session_id": .string(sessionID), "setting": .string("clear")],
        ["session_id": .string(sessionID), "setting": .string("send")],
        ["session_id": .string(sessionID), "setting": .null],
        ["session_id": .string(sessionID), "setting": .string("ship"), "pr_url": .int(7)],
        ["session_id": .string(sessionID), "setting": .string("ship"), "pr_url": .string(" ")],
    ] as [[String: JSONValue]])
    func refusedBeforeCrowd(_ arguments: [String: JSONValue]) async {
        let recorder = Recorder()
        await #expect(throws: MCPToolInputError.self) {
            _ = try await MCPToolCatalog.setMergeSetting.run(arguments, recorder.invoke, caller: Self.caller)
        }
        #expect(recorder.calls.isEmpty)
    }

    @Test func theSchemaOffersTheThreeSettings() {
        let schema = MCPToolCatalog.setMergeSetting.inputSchema.objectValue
        let properties = schema?["properties"]?.objectValue
        #expect(properties?.keys.sorted() == ["pr_url", "session_id", "setting"])
        #expect(Set(properties?["setting"]?.objectValue?["enum"]?.arrayValue ?? [])
            == [.string("ship"), .string("ask"), .string("hold")])
        #expect(schema?["required"] == .array([.string("session_id"), .string("setting")]))
        #expect(MCPToolCatalog.setMergeSetting.description.contains("only when the operator said to"))
    }

    @Test func onlySessionsMergeHasIt() async {
        let others = Set(MCPScope.allCases).subtracting([.sessionsMerge])
        #expect(MCPToolCatalog.tools(for: [.sessionsMerge]).map(\.name) == ["set_merge_setting"])
        #expect(!MCPToolCatalog.tools(for: others).map(\.name).contains("set_merge_setting"))
        #expect(!MCPToolCatalog.tools(for: MCPScope.stdioDefault).map(\.name).contains("set_merge_setting"))
        let recorder = Recorder()
        let outcome = await MCPServer(serverVersion: "test").handle(
            MCPRequest(id: .number(1), method: "tools/call", params: [
                "name": .string("set_merge_setting"),
                "arguments": .object(["session_id": .string(Self.sessionID), "setting": .string("ship")]),
            ]),
            scopes: others, invoke: recorder.invoke)
        guard case .reply(let reply) = outcome, case .error(_, let message, _) = reply.payload else {
            Issue.record("expected a protocol error, got \(outcome)"); return
        }
        #expect(message.contains("Unknown tool"))
        #expect(recorder.calls.isEmpty)
    }
}
