import CrowCore
import Foundation
import Testing

@testable import CrowIPC

/// `get_session_activity` (CROW-1559). Every transcript here is synthetic: no
/// test reads a real `~/.claude/projects` or Codex file (ADR 0012, #1484).
@Suite("MCP get_session_activity (CROW-1559)")
struct MCPSessionActivityTests {

    static let sessionID = "5B0E9A3C-2F4D-4C1B-9E7A-6D8F0A1B2C3D"
    static let transcriptPath = "/Users/someone/.claude/projects/-tmp-wt/conv.jsonl"

    /// A `get-session-transcript` result shaped as the engine returns it.
    static func rpc(
        _ events: [JSONValue], supported: Bool = true, truncated: Bool = false,
        agentState: String? = "working"
    ) -> [String: JSONValue] {
        var o: [String: JSONValue] = [
            "session_id": .string(sessionID),
            "agent_kind": .string("claude-code"),
            "terminal_id": .string("0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0"),
            "supported": .bool(supported),
            "events": .array(events),
        ]
        if supported {
            o["path"] = .string(transcriptPath)
            o["format"] = .string("claude")
            o["cursor"] = .int(123_456)
            o["truncated"] = .bool(truncated)
            o["reset"] = .bool(true)
            o["usage"] = .object(["used_tokens": .int(1000), "model": .string("claude-opus-5-5")])
        }
        if let agentState { o["agent_state"] = .string(agentState) }
        return o
    }

    static func event(
        _ kind: String, _ text: String = "", tool: String? = nil, id: String? = nil,
        ts: String? = nil, extra: [String: JSONValue] = [:]
    ) -> JSONValue {
        var o: [String: JSONValue] = ["kind": .string(kind), "text": .string(text)]
        if let tool { o["tool_name"] = .string(tool) }
        if let id { o["tool_id"] = .string(id) }
        if let ts { o["ts"] = .string(ts) }
        return .object(o.merging(extra) { _, new in new })
    }

    static let petQuestions: JSONValue = .array([
        .object([
            "question": .string("Which pet?"),
            "header": .string("Pet"),
            "multi_select": .bool(false),
            "options": .array([
                .object(["label": .string("Cat"), "description": .string("meow")]),
                .object(["label": .string("Dog"), "description": .string("woof")]),
            ]),
        ]),
    ])

    private func activity(_ rpc: [String: JSONValue], turns: Int = 10) -> [String: JSONValue] {
        MCPToolCatalog.sessionActivity(from: rpc, turns: turns)
    }

    // MARK: - full_reply

    private func reply(_ events: [JSONValue], offset: Int = 0) -> JSONValue? {
        MCPToolCatalog.sessionActivity(from: Self.rpc(events), turns: 1, replyOffset: offset)["last_reply"]
    }

    @Test("full_reply returns the latest message whole, joined over the events it came in")
    func fullReply() throws {
        let long = String(repeating: "a", count: 5_000)
        let events = [
            Self.event("assistant", "Earlier."), Self.event("user", "Go on"),
            Self.event("assistant", long, ts: "t1"), Self.event("assistant", "Done.", ts: "t2"),
            Self.event("tool_use", "ls", tool: "Bash"),
        ]
        let out = try #require(reply(events)?.objectValue)
        #expect(out["text"] == .string(long + "\n\nDone."))
        #expect(out["ts"] == .string("t2"))
        #expect(out["total_chars"] == .int(5_007))
        #expect(out["next_offset"] == .null)
        #expect(activity(Self.rpc(events))["last_reply"] == nil, "only when asked for")
        #expect(reply([Self.event("user", "hi")]) == .null)
    }

    @Test("A very long reply comes in pages that join up")
    func fullReplyPages() throws {
        let text = (0..<9_000).map { "\($0) é" }.joined(separator: " ")
        var whole = "", offset = 0, pages = 0
        while true {
            let page = try #require(reply([Self.event("assistant", text)], offset: offset)?.objectValue)
            let part = try #require(page["text"]?.stringValue)
            #expect(part.count <= MCPToolCatalog.maxActivityReplyChars)
            whole += part
            pages += 1
            guard let next = page["next_offset"]?.intValue else { break }
            offset = next
        }
        #expect(pages > 1)
        #expect(whole == text)
        let past = try #require(reply([Self.event("assistant", "Short")], offset: 99)?.objectValue)
        #expect(past["text"] == .string(""))
        #expect(past["next_offset"] == .null)
    }

    @Test("A key is redacted also where two pages meet", arguments: [
        "sk-citadel-TESTTESTTESTTESTTESTTEST", "crv_machine_TESTTEST" + String(repeating: "0f", count: 20),
    ])
    func fullReplyRedacts(_ key: String) throws {
        let text = String(repeating: "a", count: MCPToolCatalog.maxActivityReplyChars - 12) + " " + key + " end"
        for offset in [0, MCPToolCatalog.maxActivityReplyChars] {
            let page = try #require(reply([Self.event("assistant", text)], offset: offset)?.objectValue?["text"]?.stringValue)
            #expect(!page.contains("sk-citadel") && !page.contains("crv_") && !page.contains("TESTTEST"), "\(page.suffix(60))")
        }
    }

    @Test("full_reply and reply_offset are checked")
    func fullReplyArguments() throws {
        #expect(try MCPToolCatalog.activityReplyOffset([:]) == nil)
        #expect(try MCPToolCatalog.activityReplyOffset(["full_reply": .bool(false)]) == nil)
        #expect(try MCPToolCatalog.activityReplyOffset(["full_reply": .bool(true)]) == 0)
        #expect(try MCPToolCatalog.activityReplyOffset(["full_reply": .bool(true), "reply_offset": .int(7)]) == 7)
        for bad: [String: JSONValue] in [
            ["full_reply": .string("yes")], ["reply_offset": .int(7)],
            ["full_reply": .bool(true), "reply_offset": .int(-1)],
        ] {
            #expect(throws: MCPToolInputError.self) { _ = try MCPToolCatalog.activityReplyOffset(bad) }
        }
    }

    // MARK: - SDK-runtime sessions (#1621)

    /// What the transcript RPC adds for an SDK session.
    static func sdkRPC(
        _ events: [JSONValue], doingNow: String?, pending: JSONValue = .null, subagents: Int = 0,
        tasks: [JSONValue] = [], agentState: String = "working", supported: Bool = true
    ) -> [String: JSONValue] {
        var o = rpc(events, supported: supported, agentState: agentState)
        o["agent_runtime"] = .string("sdk")
        o["doing_now"] = doingNow.map { .string($0) } ?? .null
        o["pending_request"] = pending
        o["running_subagents"] = .int(subagents)
        o["background_tasks"] = .array(tasks)
        return o
    }

    static func task(_ id: String, _ kind: String, _ description: String, parent: String? = nil) -> JSONValue {
        .object([
            "task_id": .string(id), "kind": .string(kind), "description": .string(description),
            "started_at": .string("2026-12-08T20:00:01.000Z"), "parent_task_id": parent.map { .string($0) } ?? .null,
        ])
    }

    @Test("For an SDK session the background work its turn left running is listed, with or without a transcript")
    func sdkBackgroundTasks() throws {
        let key = "sk-citadel-" + String(repeating: "A", count: 40)
        let tasks = [
            Self.task("b1", "shell", "Run the parity gates"),
            Self.task("k1", "subagent", "Survey with \(key) " + String(repeating: "x", count: 3_000), parent: "a0"),
        ]
        let out = activity(Self.sdkRPC(
            [Self.event("user", "run the gates")], doingNow: "Running 1 subagent and 1 background command",
            subagents: 1, tasks: tasks, agentState: "working"))
        let listed = try #require(out["background_tasks"]?.arrayValue).compactMap(\.objectValue)
        #expect(listed.map { $0["task_id"] } == [.string("b1"), .string("k1")])
        #expect(listed[0]["kind"] == .string("shell"))
        #expect(listed[0]["description"] == .string("Run the parity gates"))
        #expect(listed[0]["parent_task_id"] == .null)
        #expect(listed[0]["truncated"] == nil)
        #expect(listed[1]["parent_task_id"] == .string("a0"))
        #expect(listed[1]["truncated"] == .bool(true))
        let description = try #require(listed[1]["description"]?.stringValue)
        #expect(description.count == MCPToolCatalog.maxActivityTextChars)
        #expect(!description.contains(key))
        #expect(out["doing_now"] == .string("Running 1 subagent and 1 background command"))

        let bare = activity(Self.sdkRPC([], doingNow: "1 background command: make", tasks: [tasks[0]], supported: false))
        #expect(bare["background_tasks"]?.arrayValue?.count == 1)
        #expect(activity(Self.sdkRPC([], doingNow: nil))["background_tasks"] == .array([]))
    }

    @Test("For an SDK session the runtime's doing_now decides current_tool, and recent stays the transcript's")
    func sdkCurrentTool() throws {
        let events = [
            Self.event("user", "run the tests"),
            Self.event("tool_call", "swift test", tool: "Bash", id: "toolu_2", ts: "2026-12-01T10:01:00Z"),
        ]
        let out = activity(Self.sdkRPC(events, doingNow: "Running swift", subagents: 1))
        #expect(out["doing_now"] == .string("Running swift"))
        #expect(out["running_subagents"] == .int(1))
        #expect(out["pending_request"] == .null)
        let current = try #require(out["current_tool"]?.objectValue)
        #expect(current["doing_now"] == .string("Running swift"))
        #expect(current["tool_name"] == .string("Bash"))
        #expect(out["recent"]?.arrayValue?.count == 2)

        // The runtime says the turn is over: an unpaired call in the
        // transcript is not running.
        let idle = activity(Self.sdkRPC(events, doingNow: nil, agentState: "idle"))
        #expect(idle["current_tool"] == .null)
        #expect(idle["agent_state"] == .string("idle"))
    }

    @Test("For an SDK session a pending question comes from the runtime, an approval is no question")
    func sdkPendingQuestion() throws {
        let question: JSONValue = .object([
            "id": .string("req:pet"), "kind": .string("user_input"), "tool_name": .string("AskUserQuestion"),
            "since": .string("2026-12-08T20:00:04.000Z"), "response_capability": .string("live"),
            "item_id": .string("item:pet"),
            "questions": .array([.object([
                "id": .string("q1"), "header": .string("Pet"), "question": .string("Which pet?"),
                "multi_select": .bool(false),
                "options": .array([.object(["label": .string("Cat"), "description": .string("meow")])]),
            ])]),
        ])
        let out = activity(Self.sdkRPC(
            [Self.event("user", "ask me")], doingNow: "Waiting for your answer", pending: question,
            agentState: "waiting_permission"))
        let pending = try #require(out["pending_question"]?.objectValue)
        #expect(pending["tool_id"] == .string("item:pet"))
        #expect(pending["request_id"] == .string("req:pet"))
        #expect(pending["asked_at"] == .string("2026-12-08T20:00:04.000Z"))
        let first = try #require(pending["questions"]?.arrayValue?.first?.objectValue)
        #expect(first["question"] == .string("Which pet?"))
        #expect(first["options"]?.arrayValue?.count == 1)
        // The summary carries no questions.
        let summary = try #require(out["pending_request"]?.objectValue)
        #expect(summary["id"] == .string("req:pet"))
        #expect(summary["questions"] == nil)

        // An unpaired AskUserQuestion in the transcript isn't pending when
        // the runtime's request is an approval.
        let approval: JSONValue = .object([
            "id": .string("req:1"), "kind": .string("command"), "tool_name": .string("Bash"),
            "since": .string("2026-12-08T20:00:04.000Z"), "response_capability": .string("live"),
        ])
        let asked = activity(Self.sdkRPC(
            [Self.event("tool_call", "", tool: "AskUserQuestion", id: "toolu_q",
                        extra: ["questions": Self.petQuestions])],
            doingNow: "Waiting for approval: Bash", pending: approval, agentState: "waiting_permission"))
        #expect(asked["pending_question"] == .null)
        #expect(asked["pending_request"]?.objectValue?["kind"] == .string("command"))
    }

    @Test("A terminal session's result has no runtime fields")
    func terminalSessionHasNoRuntimeFields() {
        let out = activity(Self.rpc([Self.event("user", "hi")]))
        #expect(out["doing_now"] == nil)
        #expect(out["pending_request"] == nil)
        #expect(out["running_subagents"] == nil)
        #expect(out["background_tasks"] == nil)
    }

    @Test("An SDK session with no transcript yet still reports what its runtime says")
    func sdkWithoutTranscript() {
        let out = activity(Self.sdkRPC([], doingNow: "Thinking", supported: false))
        #expect(out["supported"] == .bool(false))
        #expect(out["doing_now"] == .string("Thinking"))
    }

    // MARK: - Shape

    @Test("A pending AskUserQuestion is reported with its tool_id and questions as answer-question takes them")
    func pendingQuestion() throws {
        let out = activity(Self.rpc([
            Self.event("user", "pick a pet for the fixture", ts: "2026-12-01T10:00:00Z"),
            Self.event("assistant", "I need to ask first."),
            Self.event("tool_call", "Which pet?", tool: "AskUserQuestion", id: "toolu_pet",
                       ts: "2026-12-01T10:00:05Z", extra: ["questions": Self.petQuestions]),
        ], agentState: "waiting_permission"))

        let pending = try #require(out["pending_question"]?.objectValue)
        #expect(pending["tool_id"] == .string("toolu_pet"))
        #expect(pending["questions"] == Self.petQuestions, "same shape and option order answer-question plans against")
        #expect(pending["asked_at"] == .string("2026-12-01T10:00:05Z"))
        #expect(out["agent_state"] == .string("waiting_permission"))
        #expect(out["current_tool"]?.objectValue?["tool_name"] == .string("AskUserQuestion"))
        #expect(out["last_prompt"]?.objectValue?["text"] == .string("pick a pet for the fixture"))
        #expect(out["last_prompt"]?.objectValue?["ts"] == .string("2026-12-01T10:00:00Z"))
    }

    @Test("An answered question is not pending, even when its result is outside the recent window")
    func answeredQuestionOutsideWindow() {
        var events: [JSONValue] = [
            Self.event("user", "go"),
            Self.event("tool_call", "Which pet?", tool: "AskUserQuestion", id: "toolu_pet",
                       extra: ["questions": Self.petQuestions]),
            Self.event("tool_result", "Cat", id: "toolu_pet"),
        ]
        for i in 0..<20 { events.append(Self.event("assistant", "step \(i)")) }
        let out = activity(Self.rpc(events), turns: 3)
        #expect(out["pending_question"] == .null)
        #expect(out["current_tool"] == .null)
        #expect(out["recent"]?.arrayValue?.count == 3)
    }

    @Test("A running tool call is current_tool; a finished one is not")
    func runningToolCall() throws {
        let out = activity(Self.rpc([
            Self.event("user", "run the tests"),
            Self.event("tool_call", "ls", tool: "Bash", id: "toolu_1"),
            Self.event("tool_result", "a b c", id: "toolu_1"),
            Self.event("tool_call", "swift test --package-path Packages/CrowIPC", tool: "Bash", id: "toolu_2",
                       ts: "2026-12-01T10:01:00Z"),
        ]))
        let current = try #require(out["current_tool"]?.objectValue)
        #expect(current["tool_name"] == .string("Bash"))
        #expect(current["tool_id"] == .string("toolu_2"))
        #expect(current["input"] == .string("swift test --package-path Packages/CrowIPC"))
        #expect(current["started_at"] == .string("2026-12-01T10:01:00Z"))
        #expect(out["pending_question"] == .null)
    }

    @Test("A turn end or a new prompt closes a call that never got a result")
    func danglingCallsCloseAtTurnBoundaries() {
        for boundary in [Self.event("turn_end"), Self.event("user", "never mind")] {
            let out = activity(Self.rpc([
                Self.event("tool_call", "Which pet?", tool: "AskUserQuestion", id: "toolu_pet",
                           extra: ["questions": Self.petQuestions]),
                boundary,
            ]))
            #expect(out["current_tool"] == .null)
            #expect(out["pending_question"] == .null)
        }
    }

    @Test("Text is capped at 2,000 characters and tool results at 500, flagged only when cut")
    func capping() throws {
        let long = String(repeating: "a", count: 2_500)
        let out = activity(Self.rpc([
            Self.event("user", long),
            Self.event("assistant", String(repeating: "b", count: 2_000)),
            Self.event("tool_call", "cat big.log", tool: "Bash", id: "t"),
            Self.event("tool_result", String(repeating: "c", count: 600), id: "t"),
            Self.event("tool_result", String(repeating: "d", count: 500), id: "t2"),
        ]))
        let recent = (out["recent"]?.arrayValue ?? []).compactMap { $0.objectValue }
        #expect(recent.count == 5)
        #expect(recent[0]["text"]?.stringValue?.count == 2_000)
        #expect(recent[0]["truncated"] == .bool(true))
        #expect(recent[1]["text"]?.stringValue?.count == 2_000)
        #expect(recent[1]["truncated"] == nil, "exactly at the cap is not cut")
        #expect(recent[2]["truncated"] == nil)
        #expect(recent[3]["text"]?.stringValue?.count == 500)
        #expect(recent[3]["truncated"] == .bool(true))
        #expect(recent[4]["text"]?.stringValue?.count == 500)
        #expect(recent[4]["truncated"] == nil)
        let prompt = try #require(out["last_prompt"]?.objectValue)
        #expect(prompt["text"]?.stringValue?.count == 2_000)
        #expect(prompt["truncated"] == .bool(true))
    }

    @Test("A cut never splits an emoji or a multi-byte character")
    func capKeepsGraphemesWhole() throws {
        // A family emoji is one Character of 7 scalars and 25 UTF-8 bytes.
        let family = "👨‍👩‍👧‍👦"
        let text = String(repeating: "é", count: 1_999) + family + "tail"
        let (cut, didCut) = MCPToolCatalog.cap(text, 2_000)
        #expect(didCut)
        #expect(cut.hasSuffix(family))
        #expect(cut.count == 2_000)
        // Round-trips through UTF-8 intact.
        #expect(String(decoding: Data(cut.utf8), as: UTF8.self) == cut)

        let out = activity(Self.rpc([Self.event("assistant", text)]))
        let first = try #require(out["recent"]?.arrayValue?.first?.objectValue)
        #expect(first["text"]?.stringValue?.hasSuffix(family) == true)
    }

    @Test("A pending question's strings are capped, its options kept in order, and it is flagged")
    func pendingQuestionIsCapped() throws {
        let huge = String(repeating: "q", count: 20_000)
        let questions: JSONValue = .array([
            .object([
                "question": .string(huge),
                "header": .string(String(repeating: "h", count: 1_000)),
                "multi_select": .bool(true),
                "options": .array([
                    .object(["label": .string("Cat"), "description": .string(huge)]),
                    .object(["label": .string(String(repeating: "l", count: 1_000)), "description": .string("woof")]),
                ]),
            ]),
            Self.petQuestions.arrayValue![0],
        ])
        let out = activity(Self.rpc([
            Self.event("tool_call", "q", tool: "AskUserQuestion", id: "toolu_big", extra: ["questions": questions]),
        ]))
        let pending = try #require(out["pending_question"]?.objectValue)
        let qs = try #require(pending["questions"]?.arrayValue?.compactMap { $0.objectValue })
        #expect(qs.count == 2)
        let big = qs[0]
        #expect(big["question"]?.stringValue?.count == MCPToolCatalog.maxActivityTextChars)
        #expect(big["header"]?.stringValue?.count == MCPToolCatalog.maxQuestionShortChars)
        #expect(big["multi_select"] == .bool(true))
        #expect(big["truncated"] == .bool(true))
        let options = try #require(big["options"]?.arrayValue?.compactMap { $0.objectValue })
        #expect(options.map { $0["label"]?.stringValue?.prefix(3) } == ["Cat", "lll"], "order and indexes kept")
        #expect(options[0]["description"]?.stringValue?.count == MCPToolCatalog.maxActivityToolResultChars)
        #expect(options[1]["label"]?.stringValue?.count == MCPToolCatalog.maxQuestionShortChars)
        #expect(options[1]["description"] == .string("woof"))
        // The small question is untouched and not flagged.
        #expect(JSONValue.object(qs[1]) == Self.petQuestions.arrayValue![0])

        let bytes = try JSONEncoder().encode(JSONValue.object(out)).count
        #expect(bytes < 10_000, "answer is \(bytes) bytes")
    }

    @Test("tool_id goes through the scrubber like every other string")
    func toolIDIsScrubbed() throws {
        let key = "sk-citadel-TESTTESTTEST"
        let out = activity(Self.rpc([
            Self.event("tool_call", "ls", tool: "Bash", id: "id-\(key)"),
            Self.event("tool_call", "Which pet?", tool: "AskUserQuestion", id: "q-\(Self.transcriptPath)",
                       extra: ["questions": Self.petQuestions]),
        ]))
        let text = String(decoding: try JSONEncoder().encode(JSONValue.object(out)), as: UTF8.self)
        #expect(!text.contains(key))
        #expect(!text.contains(Self.transcriptPath))
        #expect(out["pending_question"]?.objectValue?["tool_id"]
            == .string("q-\(MCPToolCatalog.transcriptPathPlaceholder)"))
    }

    @Test("supported: false passes through with its reason and agent_state")
    func unsupportedPassesThrough() {
        var rpc: [String: JSONValue] = [
            "session_id": .string(Self.sessionID),
            "agent_kind": .string("cursor"),
            "terminal_id": .null,
            "supported": .bool(false),
            "events": .array([]),
            "reason": .string("Chat view is not supported for cursor yet."),
            "agent_state": .string("exited"),
        ]
        var out = activity(rpc)
        #expect(out["supported"] == .bool(false))
        #expect(out["reason"] == .string("Chat view is not supported for cursor yet."))
        #expect(out["agent_state"] == .string("exited"))
        #expect(out["agent_kind"] == .string("cursor"))
        #expect(out["recent"] == nil)
        #expect(out["terminal_id"] == nil)

        rpc["reason"] = nil
        out = activity(rpc)
        #expect(out["reason"]?.stringValue?.isEmpty == false)
    }

    @Test("path, cursor, format and the other local-only keys are absent")
    func noLocalKeys() {
        let out = activity(Self.rpc([Self.event("user", "hi")]))
        for key in ["path", "cursor", "format", "reset", "terminal_id", "usage", "events"] {
            #expect(out[key] == nil, "\(key) must not leave the tool")
        }
        #expect(Set(out.keys) == [
            "session_id", "agent_kind", "agent_state", "supported", "current_tool",
            "pending_question", "last_prompt", "recent", "events_in_window", "history_truncated",
        ])
    }

    @Test("No string in the result carries the RPC's transcript path")
    func transcriptPathIsScrubbed() throws {
        let out = activity(Self.rpc([
            Self.event("user", "read \(Self.transcriptPath) please"),
            Self.event("tool_call", "cat \(Self.transcriptPath)", tool: "Bash", id: "t"),
        ]))
        let encoded = try JSONEncoder().encode(JSONValue.object(out))
        let text = String(decoding: encoded, as: UTF8.self)
        #expect(!text.contains(Self.transcriptPath))
        #expect(!text.contains("conv.jsonl"))
        #expect(text.contains(MCPToolCatalog.transcriptPathPlaceholder))
    }

    @Test("Gateway keys are redacted the way log sync redacts them (#1484)")
    func gatewayKeysAreRedacted() throws {
        let key = "sk-citadel-TESTTESTTEST"
        let out = activity(Self.rpc([
            Self.event("user", "the key is \(key)"),
            Self.event("tool_call", "echo $KEY", tool: "Bash", id: "t"),
            Self.event("tool_result", "ANTHROPIC_CUSTOM_HEADERS=x-key: \(key)", id: "t"),
            Self.event("tool_call", "Which key?", tool: "AskUserQuestion", id: "q", extra: [
                "questions": .array([.object([
                    "question": .string("Use \(key)?"), "header": .string("Key"),
                    "multi_select": .bool(false),
                    "options": .array([.object(["label": .string(key), "description": .string("")])]),
                ])]),
            ]),
        ]))
        let text = String(decoding: try JSONEncoder().encode(JSONValue.object(out)), as: UTF8.self)
        #expect(!text.contains(key))
        #expect(text.contains(TranscriptRedactor.replacement))
    }

    @Test("Pasted blocks are counted, not copied")
    func pastesAreCounted() throws {
        let out = activity(Self.rpc([
            Self.event("user", "look at this", extra: [
                "pastes": .array([.object(["text": .string("SECRET PASTE BODY"), "offset": .int(0)])]),
                "source": .string("look at this SECRET PASTE BODY"),
            ]),
        ]))
        let prompt = try #require(out["last_prompt"]?.objectValue)
        #expect(prompt["text"] == .string("look at this"))
        #expect(prompt["pasted_blocks"] == .int(1))
        let text = String(decoding: try JSONEncoder().encode(JSONValue.object(out)), as: UTF8.self)
        #expect(!text.contains("SECRET PASTE BODY"))
    }

    // MARK: - Size

    @Test("A huge page of events still yields a bounded answer")
    func largeEventPage() throws {
        var events: [JSONValue] = [Self.event("user", "start")]
        for i in 0..<20_000 {
            events.append(Self.event("tool_call", "step \(i)", tool: "Bash", id: "t\(i)"))
            events.append(Self.event("tool_result", String(repeating: "x", count: 2_001), id: "t\(i)"))
        }
        let out = activity(Self.rpc(events, truncated: true), turns: 50)
        #expect(out["recent"]?.arrayValue?.count == 50)
        #expect(out["events_in_window"] == .int(40_001))
        #expect(out["history_truncated"] == .bool(true))
        #expect(out["current_tool"] == .null)
        let bytes = try JSONEncoder().encode(JSONValue.object(out)).count
        // 50 events at ≤2,000 characters plus a prompt: well under 200 KB.
        #expect(bytes < 200_000, "answer is \(bytes) bytes")
    }

    @Test("A large transcript file is read from its tail, never whole")
    func largeTranscriptFileIsTailed() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-mcp-activity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("conv.jsonl")

        // ~8 MB of synthetic Claude records: four times the tail window.
        let filler = String(repeating: "z", count: 4_000)
        var body = #"{"type":"user","message":{"role":"user","content":"the very first prompt"}}"# + "\n"
        var i = 0
        while body.utf8.count < 4 * ChatTranscript.initialTailBytes {
            body += #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t\#(i)","name":"Bash","input":{"command":"echo \#(i)"}}]}}"# + "\n"
            body += #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t\#(i)","content":"\#(filler)"}]}}"# + "\n"
            i += 1
        }
        body += #"{"type":"user","message":{"role":"user","content":"the latest prompt"}}"# + "\n"
        body += #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"live","name":"Bash","input":{"command":"swift test"}}]}}"# + "\n"
        try Data(body.utf8).write(to: file)

        let page = try ChatTranscript.read(path: file.path, format: .claude, cursor: nil)
        #expect(page.truncated)
        // Only the tail was parsed: far fewer events than the file holds.
        #expect(page.events.count < i)

        // The engine's event JSON, rebuilt for the fields the tool reads.
        let events: [JSONValue] = page.events.map { e in
            var o: [String: JSONValue] = ["kind": .string(e.kind.rawValue), "text": .string(e.text)]
            if let v = e.toolName { o["tool_name"] = .string(v) }
            if let v = e.toolID { o["tool_id"] = .string(v) }
            return .object(o)
        }
        var rpc = Self.rpc(events, truncated: page.truncated)
        rpc["path"] = .string(file.path)
        let out = activity(rpc, turns: 50)
        #expect(out["last_prompt"]?.objectValue?["text"] == .string("the latest prompt"))
        #expect(out["current_tool"]?.objectValue?["tool_id"] == .string("live"))
        #expect(out["history_truncated"] == .bool(true))
        let bytes = try JSONEncoder().encode(JSONValue.object(out)).count
        #expect(bytes < 200_000, "answer is \(bytes) bytes")
    }

    // MARK: - Arguments and the RPC call

    @Test("Calls get-session-transcript with no cursor or path, and asks for agent_state")
    func rpcParams() async throws {
        let recorder = ActivityInvokeRecorder(reply: Self.rpc([Self.event("user", "hi")]))
        let result = try await MCPToolCatalog.getSessionActivity.run(
            ["session_id": .string(Self.sessionID), "turns": .int(3)], recorder.invoke)
        #expect(recorder.calls.count == 1)
        #expect(recorder.calls.first?.0 == "get-session-transcript")
        #expect(recorder.calls.first?.1 == [
            "session_id": .string(Self.sessionID),
            "include_agent_state": .bool(true),
        ])
        #expect(result.objectValue?["path"] == nil)
        #expect(result.objectValue?["last_prompt"]?.objectValue?["text"] == .string("hi"))
    }

    @Test("Bad arguments are input errors and call nothing")
    func badArguments() async {
        let bad: [[String: JSONValue]] = [
            [:],
            ["session_id": .string("my-session")],
            ["session_id": .string(Self.sessionID), "turns": .int(0)],
            ["session_id": .string(Self.sessionID), "turns": .string("ten")],
        ]
        for arguments in bad {
            let recorder = ActivityInvokeRecorder(reply: [:])
            await #expect(throws: MCPToolInputError.self) {
                _ = try await MCPToolCatalog.getSessionActivity.run(arguments, recorder.invoke)
            }
            #expect(recorder.calls.isEmpty)
        }
    }

    @Test("turns defaults to 10 and is capped at 50")
    func turnsArgument() throws {
        #expect(try MCPToolCatalog.activityTurns([:]) == 10)
        #expect(try MCPToolCatalog.activityTurns(["turns": .int(7)]) == 7)
        #expect(try MCPToolCatalog.activityTurns(["turns": .int(500)]) == 50)
    }

    // MARK: - Scope

    @Test("Only transcripts:read lists the tool; sessions:read alone does not")
    func listedOnlyUnderTranscriptsRead() async throws {
        #expect(MCPToolCatalog.tools(for: [.transcriptsRead]).map(\.name) == ["get_session_activity"])
        #expect(!MCPToolCatalog.tools(for: [.sessionsRead]).contains { $0.name == "get_session_activity" })
        let everythingElse = Set(MCPScope.allCases).subtracting([.transcriptsRead])
        #expect(!MCPToolCatalog.tools(for: everythingElse).contains { $0.name == "get_session_activity" })

        let server = MCPServer(serverVersion: "test")
        let recorder = ActivityInvokeRecorder(reply: [:])
        let listed = await server.handle(
            MCPRequest(id: .number(1), method: "tools/list", params: [:]),
            scopes: [.sessionsRead], invoke: recorder.invoke)
        guard case .reply(let response) = listed, case .result(let list) = response.payload else {
            Issue.record("expected tools/list result"); return
        }
        let names = (list["tools"]?.arrayValue ?? []).compactMap { $0.objectValue?["name"]?.stringValue }
        #expect(names.contains("get_session"))
        #expect(!names.contains("get_session_activity"))
    }

    @Test("A sessions:read-only token cannot call the tool, and nothing reaches the transcript RPC")
    func sessionsReadCannotCall() async throws {
        let server = MCPServer(serverVersion: "test")
        let recorder = ActivityInvokeRecorder(reply: Self.rpc([Self.event("user", "hi")]))
        let called = await server.handle(
            MCPRequest(id: .number(2), method: "tools/call", params: [
                "name": .string("get_session_activity"),
                "arguments": .object(["session_id": .string(Self.sessionID)]),
            ]),
            scopes: [.sessionsRead, .boardRead, .todosRead, .todosWrite], invoke: recorder.invoke)
        guard case .reply(let response) = called, case .error(_, let message, _) = response.payload else {
            Issue.record("expected a protocol error, got \(called)"); return
        }
        #expect(message.contains("Unknown tool"))
        #expect(recorder.calls.isEmpty, "a token without transcripts:read must never reach get-session-transcript")

        // With the scope, the same call goes through.
        let allowed = await server.handle(
            MCPRequest(id: .number(3), method: "tools/call", params: [
                "name": .string("get_session_activity"),
                "arguments": .object(["session_id": .string(Self.sessionID)]),
            ]),
            scopes: [.transcriptsRead], invoke: recorder.invoke)
        guard case .reply(let ok) = allowed, case .result(let result) = ok.payload else {
            Issue.record("expected a tool result, got \(allowed)"); return
        }
        #expect(result["isError"] != .bool(true))
        #expect(recorder.calls.map(\.0) == ["get-session-transcript"])
    }
}

/// Records every daemon call a tool makes, and answers with a canned result.
private final class ActivityInvokeRecorder: @unchecked Sendable {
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
