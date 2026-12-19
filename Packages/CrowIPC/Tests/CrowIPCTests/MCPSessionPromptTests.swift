import CrowCore
import Foundation
import Testing

@testable import CrowIPC

/// `send_prompt` and `answer_question` (CROW-1562): argument shaping, scope
/// filtering, and the caller reaching crowd as `mcp_origin`. The guards that
/// run in crowd are tested in CrowEngine's `MCPSendPromptTests`.
@Suite("MCP send_prompt and answer_question (CROW-1562)")
struct MCPSessionPromptTests {

    static let sessionID = "5B05B4BD-468A-45C2-BAC8-63705365D5A7"
    static let caller = MCPCaller(
        kind: .oauth, credentialID: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!,
        tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd1234")

    // MARK: - send_prompt

    @Test("send_prompt sends the session, the unmarked text and the caller, and nothing else")
    func sendPromptParams() async throws {
        let recorder = PromptInvokeRecorder(reply: [
            "sent": .bool(true), "session_id": .string(Self.sessionID),
            "agent_state": .string("idle"), "marked_as": .string("[via MCP: Claude 1a2b3c4d]"),
            "internal": .string("dropped"),
        ])
        let result = try await MCPToolCatalog.sendPrompt.run([
            "session_id": .string(Self.sessionID.lowercased()),
            "text": .string("run the tests and report"),
            "terminal_id": .string(UUID().uuidString),
            "raw": .bool(false),
        ], recorder.invoke, caller: Self.caller)

        let (method, params) = try #require(recorder.calls.first)
        #expect(method == "send")
        #expect(Set(params.keys) == ["session_id", "text", "mcp_origin"],
                "never terminal_id or raw: crowd resolves the agent terminal and never rewrites")
        #expect(params["session_id"] == .string(Self.sessionID), "canonical upper-case UUID")
        #expect(params["text"] == .string("run the tests and report"))
        let origin = try #require(try MCPWriteOrigin.from(params: params))
        #expect(origin == MCPWriteOrigin(caller: Self.caller, tool: "send_prompt"))
        #expect(result.objectValue?["internal"] == nil)
        #expect(result.objectValue?["sent"] == .bool(true))
    }

    @Test("send_prompt refuses bad input before reaching crowd")
    func sendPromptInput() async throws {
        let cases: [[String: JSONValue]] = [
            ["text": .string("hi")],
            ["session_id": .string("my-session"), "text": .string("hi")],
            ["session_id": .string("00000000-0000-0000-0000-000000000000"), "text": .string("hi")],
            ["session_id": .string(Self.sessionID)],
            ["session_id": .string(Self.sessionID), "text": .int(3)],
            ["session_id": .string(Self.sessionID), "text": .string("  ")],
            ["session_id": .string(Self.sessionID), "text": .string("\n\r\n")],
            ["session_id": .string(Self.sessionID), "text": .string("bare\rreturn")],
            ["session_id": .string(Self.sessionID), "text": .string("paste \u{1B}[201~ escape")],
            ["session_id": .string(Self.sessionID),
             "text": .string(String(repeating: "a", count: MCPPromptText.maxLength + 1))],
        ]
        for arguments in cases {
            let recorder = PromptInvokeRecorder(reply: [:])
            await #expect(throws: MCPToolInputError.self, "\(arguments)") {
                _ = try await MCPToolCatalog.sendPrompt.run(arguments, recorder.invoke, caller: Self.caller)
            }
            #expect(recorder.calls.isEmpty)
        }
    }

    @Test("send_prompt passes multi-line text with tabs, CRLF as LF and end newlines dropped (crow#1792)")
    func sendPromptMultiline() async throws {
        let recorder = PromptInvokeRecorder(reply: ["sent": .bool(true)])
        _ = try await MCPToolCatalog.sendPrompt.run([
            "session_id": .string(Self.sessionID),
            "text": .string("Do these:\r\n1. build\r\n2. test\n\n```\nfunc f() {\n\treturn\n}\n```\n"),
        ], recorder.invoke, caller: Self.caller)
        let (_, params) = try #require(recorder.calls.first)
        #expect(params["text"] == .string("Do these:\n1. build\n2. test\n\n```\nfunc f() {\n\treturn\n}\n```"))
    }

    // MARK: - answer_question

    @Test("answer_question passes tool_id and answers through, with the caller")
    func answerQuestionPassesThrough() async throws {
        let recorder = PromptInvokeRecorder(reply: ["delivered": .string("picker"), "x": .int(1)])
        let result = try await MCPToolCatalog.answerQuestion.run([
            "session_id": .string(Self.sessionID),
            "tool_id": .string("toolu_pet"),
            "answers": .array([
                .object(["selected": .array([.int(1)])]),
                .object(["selected": .array([.int(0), .int(2)]), "other": .string("Ham"), "extra": .bool(true)]),
                .object(["other": .string("Teal")]),
            ]),
        ], recorder.invoke, caller: Self.caller)

        let (method, params) = try #require(recorder.calls.first)
        #expect(method == "answer-question")
        #expect(Set(params.keys) == ["session_id", "tool_id", "answers", "mcp_origin"])
        #expect(params["tool_id"] == .string("toolu_pet"))
        #expect(params["answers"] == .array([
            .object(["selected": .array([.int(1)])]),
            .object(["selected": .array([.int(0), .int(2)]), "other": .string("Ham")]),
            .object(["selected": .array([]), "other": .string("Teal")]),
        ]))
        #expect(try MCPWriteOrigin.from(params: params)?.tool == "answer_question")
        #expect(result == .object(["delivered": .string("picker")]))
    }

    @Test("answer_question refuses malformed answers before reaching crowd")
    func answerQuestionInput() async throws {
        let base: [String: JSONValue] = ["session_id": .string(Self.sessionID), "tool_id": .string("t")]
        let cases: [[String: JSONValue]] = [
            base,
            base.merging(["answers": .array([])]) { $1 },
            base.merging(["answers": .string("1")]) { $1 },
            base.merging(["answers": .array([.int(1)])]) { $1 },
            base.merging(["answers": .array([.object(["selected": .array([.int(-1)])])])]) { $1 },
            base.merging(["answers": .array([.object(["selected": .string("0")])])]) { $1 },
            base.merging(["answers": .array([.object(["other": .int(1)])])]) { $1 },
            base.merging(["answers": .array([.object([
                "other": .string(String(repeating: "x", count: AskUserQuestionPicker.maxOtherChars + 1)),
            ])])]) { $1 },
            base.merging(["answers": .array(Array(repeating: .object([:]), count: 9))]) { $1 },
            // crow#1623: tool_id or request_id, never both.
            base.merging(["answers": .array([.object([:])]), "request_id": .string("request:claude:t")]) { $1 },
            base.merging(["answers": .array([.object([:])]), "tool_id": .int(1)]) { $1 },
        ]
        for arguments in cases {
            let recorder = PromptInvokeRecorder(reply: [:])
            await #expect(throws: MCPToolInputError.self, "\(arguments)") {
                _ = try await MCPToolCatalog.answerQuestion.run(arguments, recorder.invoke, caller: Self.caller)
            }
            #expect(recorder.calls.isEmpty)
        }
    }

    @Test("An RPC refusal (already answered) comes back as isError with crowd's message")
    func answerQuestionSurfacesRPCError() async throws {
        let server = MCPServer(serverVersion: "test")
        let outcome = await server.handle(
            MCPRequest(id: .number(1), method: "tools/call", params: [
                "name": .string("answer_question"),
                "arguments": .object([
                    "session_id": .string(Self.sessionID), "tool_id": .string("toolu_pet"),
                    "answers": .array([.object(["selected": .array([.int(0)])])]),
                ]),
            ]),
            scopes: [.sessionsPrompt], caller: Self.caller,
            invoke: { _, _ in throw Refused(message: "This question was already answered.") })
        guard case .reply(let response) = outcome, case .result(let result) = response.payload else {
            Issue.record("expected a tool result, got \(outcome)"); return
        }
        #expect(result["isError"] == .bool(true))
        let text = result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue ?? ""
        #expect(text.contains("This question was already answered."))
    }

    // MARK: - SDK sessions (crow#1623)

    @Test("answer_question without tool_id leaves the pick to crowd; request_id passes through")
    func answerQuestionWithoutToolID() async throws {
        let answers: JSONValue = .array([.object(["selected": .array([.int(0)])])])
        let recorder = PromptInvokeRecorder(reply: ["delivered": .string("runtime"), "request_id": .string("r")])
        let result = try await MCPToolCatalog.answerQuestion.run(
            ["session_id": .string(Self.sessionID), "answers": answers], recorder.invoke, caller: Self.caller)
        #expect(result == .object(["delivered": .string("runtime"), "request_id": .string("r")]))
        #expect(recorder.calls.first?.1["tool_id"] == nil)
        #expect(recorder.calls.first?.1["request_id"] == nil)

        _ = try await MCPToolCatalog.answerQuestion.run(
            ["session_id": .string(Self.sessionID), "answers": answers, "request_id": .string("request:claude:q")],
            recorder.invoke, caller: Self.caller)
        #expect(recorder.calls.last?.1["request_id"] == .string("request:claude:q"))
    }

    @Test("approve_request sends the decision, the request and the caller; never Always allow")
    func approveRequestParams() async throws {
        let recorder = PromptInvokeRecorder(reply: [
            "session_id": .string(Self.sessionID), "request_id": .string("request:claude:a"),
            "decision": .string("decline"),
        ])
        let result = try await MCPToolCatalog.approveRequest.run([
            "session_id": .string(Self.sessionID), "request_id": .string("request:claude:a"),
            "decision": .string("decline"), "message": .string("use rg instead"),
        ], recorder.invoke, caller: Self.caller)
        #expect(result.objectValue?["decision"] == .string("decline"))
        let call = try #require(recorder.calls.first)
        #expect(call.0 == "approve")
        #expect(call.1["decision"] == .string("decline"))
        #expect(call.1["message"] == .string("use rg instead"), "crowd marks it, not this layer")
        #expect(call.1[MCPWriteOrigin.paramKey] != nil)

        for bad: [String: JSONValue] in [
            ["session_id": .string(Self.sessionID), "decision": .string("accept-for-session")],
            ["session_id": .string(Self.sessionID), "decision": .string("accept_for_session")],
            ["session_id": .string(Self.sessionID), "decision": .string("maybe")],
            ["session_id": .string(Self.sessionID)],
            ["session_id": .string(Self.sessionID), "decision": .string("accept"), "message": .string("x")],
            ["session_id": .string("not-a-uuid"), "decision": .string("accept")],
        ] {
            let refused = PromptInvokeRecorder(reply: [:])
            await #expect(throws: MCPToolInputError.self, "\(bad)") {
                _ = try await MCPToolCatalog.approveRequest.run(bad, refused.invoke, caller: Self.caller)
            }
            #expect(refused.calls.isEmpty)
        }
    }

    @Test("interrupt_session sends only the session and the caller, never force")
    func interruptSessionParams() async throws {
        let recorder = PromptInvokeRecorder(reply: [
            "session_id": .string(Self.sessionID), "outcome": .string("interrupt_requested"),
            "interrupted": .bool(true), "force": .bool(false),
        ])
        let result = try await MCPToolCatalog.interruptSession.run(
            ["session_id": .string(Self.sessionID)], recorder.invoke, caller: Self.caller)
        #expect(result.objectValue?["outcome"] == .string("interrupt_requested"))
        #expect(result.objectValue?["force"] == nil)
        let call = try #require(recorder.calls.first)
        #expect(call.0 == "interrupt")
        #expect(call.1["force"] == nil)
        await #expect(throws: MCPToolInputError.self) {
            _ = try await MCPToolCatalog.interruptSession.run(
                ["session_id": .string(Self.sessionID), "force": .bool(true)], recorder.invoke, caller: Self.caller)
        }
        #expect(recorder.calls.count == 1)
    }

    // MARK: - Scope and caller

    @Test("Only sessions:prompt lists the four tools")
    func scopeFiltering() async throws {
        #expect(MCPToolCatalog.tools(for: [.sessionsPrompt]).map(\.name)
            == ["send_prompt", "answer_question", "approve_request", "interrupt_session"])
        let others = Set(MCPScope.allCases).subtracting([.sessionsPrompt])
        let names = MCPToolCatalog.tools(for: others).map(\.name)
        #expect(!names.contains("send_prompt") && !names.contains("answer_question"))

        let server = MCPServer(serverVersion: "test")
        let recorder = PromptInvokeRecorder(reply: [:])
        let listed = await server.handle(
            MCPRequest(id: .number(1), method: "tools/list", params: [:]),
            scopes: [.sessionsRead], invoke: recorder.invoke)
        guard case .reply(let response) = listed, case .result(let list) = response.payload else {
            Issue.record("expected tools/list result"); return
        }
        let listedNames = (list["tools"]?.arrayValue ?? []).compactMap { $0.objectValue?["name"]?.stringValue }
        #expect(!listedNames.contains("send_prompt") && !listedNames.contains("answer_question"))

        let called = await server.handle(
            MCPRequest(id: .number(2), method: "tools/call", params: [
                "name": .string("send_prompt"),
                "arguments": .object(["session_id": .string(Self.sessionID), "text": .string("hi")]),
            ]),
            scopes: others, invoke: recorder.invoke)
        guard case .reply(let refused) = called, case .error(_, let message, _) = refused.payload else {
            Issue.record("expected a protocol error, got \(called)"); return
        }
        #expect(message.contains("Unknown tool"))
        #expect(recorder.calls.isEmpty, "a token without sessions:prompt never reaches send")
    }

    @Test("MCPServer hands the transport's caller to the tool, which forwards it as mcp_origin")
    func callerReachesCrowd() async throws {
        let server = MCPServer(serverVersion: "test")
        let recorder = PromptInvokeRecorder(reply: ["sent": .bool(true)])
        _ = await server.handle(
            MCPRequest(id: .number(1), method: "tools/call", params: [
                "name": .string("send_prompt"),
                "arguments": .object(["session_id": .string(Self.sessionID), "text": .string("hi")]),
            ]),
            scopes: [.sessionsPrompt], caller: Self.caller, invoke: recorder.invoke)
        let params = try #require(recorder.calls.first?.1)
        #expect(try MCPWriteOrigin.from(params: params)?.caller == Self.caller)

        // With no caller given (stdio), the origin says stdio.
        let stdioRecorder = PromptInvokeRecorder(reply: ["sent": .bool(true)])
        _ = await server.handle(
            MCPRequest(id: .number(2), method: "tools/call", params: [
                "name": .string("send_prompt"),
                "arguments": .object(["session_id": .string(Self.sessionID), "text": .string("hi")]),
            ]),
            scopes: [.sessionsPrompt], invoke: stdioRecorder.invoke)
        let stdioParams = try #require(stdioRecorder.calls.first?.1)
        #expect(try MCPWriteOrigin.from(params: stdioParams)?.caller == .stdio)
    }
}

private struct Refused: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Records every daemon call a tool makes, and answers with a canned result.
private final class PromptInvokeRecorder: @unchecked Sendable {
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
