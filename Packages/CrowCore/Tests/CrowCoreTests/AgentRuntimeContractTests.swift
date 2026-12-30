import Foundation
import Testing
@testable import CrowCore

/// The SDK runtime's event contract (CROW-1613, ADR 0035) against its golden
/// fixtures and `schema.json`, in `Fixtures/AgentRuntime/`. The sidecar's
/// Node tests read the same files, so these tests keep the Swift types, the
/// fixtures and the schema saying the same thing.
@Suite struct AgentRuntimeContractTests {
    /// One file per scenario, each an array of events in order.
    static let scenarios = [
        "text-only-turn",
        "thinking-and-bash",
        "edit-tool",
        "todo-list",
        "subagent",
        "approval-always-allow",
        "question-after-restart",
        "interrupted-turn",
        "usage-limit-failure",
        "image-message",
        "truncated-tool",
        "unknown-event",
        // One per tool kind a typed row draws (CROW-1628).
        "file-changes",
        "command-output",
        "web-tools",
        "file-reads",
        "mcp-tool",
        "task-progress",
        // Results whose flags change what a row may claim (CROW-1628).
        "tool-result-flags",
        // Earlier turns read back from a transcript (CROW-1686).
        "imported-history",
        // Components the agent shows, and one it updates (crow#1638).
        "component",
        // Background shells, Monitors and subagents as tasks, and the turn a
        // task's end wakes (crow#1695).
        "background-tasks",
        // Codex's turns, from its runner transcripts (crow#1870).
        "codex-plain-answer",
        "codex-command",
        "codex-multi-file-edit",
        "codex-mcp-call",
        "codex-web-search",
        "codex-plan-update",
        "codex-subagent",
        "codex-usage-limit",
        "codex-resume",
        // A Codex thread's earlier turns read back on resume (crow#1874).
        "codex-resume-history",
        // Codex's requests, steers, interrupts and option changes (crow#1871).
        "codex-command-approval",
        "codex-file-change-approval",
        "codex-elicitation",
        "codex-question",
        "codex-steer",
        "codex-interrupt",
        "codex-interrupt-approval",
        "codex-set-options",
        // MCP tasks that say how far they are (crow#1931).
        "codex-mcp-task",
        "codex-mcp-task-interrupt",
        // OpenCode's turns, from its runner transcripts (crow#2036).
        "opencode-accept-edits",
        "opencode-background-command",
        "opencode-cancel-approval",
        "opencode-command",
        "opencode-command-approval",
        "opencode-compaction",
        "opencode-dont-ask",
        "opencode-file-changes",
        "opencode-file-reads",
        "opencode-gateway",
        "opencode-image-message",
        "opencode-interrupt",
        "opencode-mcp-call",
        "opencode-patch",
        "opencode-plain-answer",
        "opencode-plan-mode",
        "opencode-question",
        "opencode-resume",
        "opencode-set-options",
        "opencode-steer",
        "opencode-subagent",
        "opencode-usage-limit",
        // Grok Build's, from recordings of 1.0.122 and 2.0.31 (crow#2042).
        "grok-1x-subagent",
        "grok-1x-turn",
        "grok-2x-edits",
        "grok-2x-rejection",
        "grok-2x-subagent",
        "grok-2x-turn",
        // Antigravity's, from recordings of 1.6.5 (crow#2044).
        "antigravity-failed-turn",
        "antigravity-rejection",
        "antigravity-self-started",
        "antigravity-subagent",
        "antigravity-turn",
        // Claude Code's suggested next message after each turn (crow#1734).
        // Last: the projection tests play every scenario in one session and
        // want it to end on a completed turn.
        "prompt-suggestion",
    ]

    /// The harness whose ids a scenario's events carry: `codex-*` are Codex's,
    /// `opencode-*` OpenCode's, `grok-*` Grok Build's and `antigravity-*` Antigravity's.
    static func harness(of scenario: String) -> AgentRuntimeHarness {
        if scenario.hasPrefix("codex-") { return .codex }
        if scenario.hasPrefix("grok-") { return .grok }
        if scenario.hasPrefix("antigravity-") { return .antigravity }
        return scenario.hasPrefix("opencode-") ? .opencode : .claude
    }

    static var fixtureDirectory: URL {
        get throws {
            let resources = try #require(Bundle.module.resourceURL)
            return resources.appendingPathComponent("Fixtures/AgentRuntime", isDirectory: true)
        }
    }

    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: try fixtureDirectory.appendingPathComponent("\(name).json"))
    }

    static func events(_ name: String) throws -> [AgentRuntimeEvent] {
        try JSONDecoder().decode([AgentRuntimeEvent].self, from: fixture(name))
    }

    static func json(_ data: Data) throws -> AgentRuntimeJSON {
        try JSONDecoder().decode(AgentRuntimeJSON.self, from: data)
    }

    static func json(_ text: String) throws -> AgentRuntimeJSON {
        try json(Data(text.utf8))
    }

    /// Decodes `data` as `T`, encodes it again, and returns both as JSON
    /// values, which compare objects by key, so key order never matters.
    static func roundTrip<T: Codable>(
        _ type: T.Type, _ data: Data
    ) throws -> (value: T, original: AgentRuntimeJSON, reencoded: AgentRuntimeJSON) {
        let value = try JSONDecoder().decode(T.self, from: data)
        let reencoded = try JSONEncoder().encode(value)
        return (value, try json(data), try json(reencoded))
    }

    // MARK: - Fixtures

    @Test func fixtureFolderHoldsTheListedFiles() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.fixtureDirectory.path)
            .filter { $0.hasSuffix(".json") }
        let expected = Self.scenarios.map { "\($0).json" }
            + ["capabilities-claude.json", "capabilities-codex.json", "capabilities-opencode.json", "capabilities-grok.json",
               "capabilities-antigravity.json",
               "status-row.json", "schema.json"]
        #expect(Set(names) == Set(expected))
    }

    @Test(arguments: AgentRuntimeContractTests.scenarios)
    func scenarioDecodesAndReencodesToTheSameJSON(_ name: String) throws {
        let result = try Self.roundTrip([AgentRuntimeEvent].self, Self.fixture(name))
        #expect(!result.value.isEmpty)
        guard case .array(let original) = result.original,
              case .array(let reencoded) = result.reencoded else {
            Issue.record("\(name) is not a JSON array")
            return
        }
        #expect(original.count == reencoded.count)
        // Event by event, so a failure names the event that changed.
        for (index, (before, after)) in zip(original, reencoded).enumerated() {
            #expect(before == after, "\(name) event \(index) changed in a round trip")
        }
    }

    @Test(arguments: AgentRuntimeContractTests.scenarios)
    func scenarioIsAWellFormedStream(_ name: String) throws {
        let events = try Self.events(name)
        let session = try #require(events.first?.sessionID)
        let harness = Self.harness(of: name).rawValue
        let item = "item:\(harness):", turnPrefix = "turn:\(harness):", requestPrefix = "request:\(harness):"
        var lastRunnerSeq: Int64 = 0
        var lastAt = ""
        for event in events {
            #expect(event.v == AgentRuntimeProtocol.version)
            #expect(event.sessionID == session)
            #expect(event.at >= lastAt, "\(name): `at` went backwards at \(event.at)")
            lastAt = event.at
            if let runnerSeq = event.runnerSeq {
                // Per runner: a new runner starts again at 1 with session.started.
                if event.type == .sessionStarted, runnerSeq == 1 {
                    lastRunnerSeq = 0
                }
                #expect(runnerSeq == lastRunnerSeq + 1, "\(name): runner_seq \(runnerSeq) after \(lastRunnerSeq)")
                lastRunnerSeq = runnerSeq
            }
            switch event.body {
            case .itemUpserted(let upserted):
                #expect(upserted.itemID.hasPrefix(item))
                #expect(upserted.turnID.hasPrefix(turnPrefix))
                if upserted.kind == .toolCall {
                    #expect(upserted.toolName != nil && upserted.toolKind != nil && upserted.input != nil)
                }
            case .itemDelta(let delta):
                #expect(delta.itemID.hasPrefix(item))
            case .requestOpened(let request), .requestResolved(let request):
                #expect(request.requestID.hasPrefix(requestPrefix))
            case .turnStarted(let turn):
                #expect(turn.turnID.hasPrefix(turnPrefix))
            case .turnCompleted(let turn):
                #expect(turn.status.isTerminal)
                #expect((turn.status == .failed) == (turn.failure != nil))
            case .taskUpdated(let task):
                #expect(!task.taskID.isEmpty)
                #expect(task.itemID.map { $0.hasPrefix(item) } ?? true)
                // A final snapshot says when the task ended; a live one doesn't.
                #expect(task.status.isLive == (task.endedAt == nil))
            case .suggestionUpdated(let suggestion):
                #expect(!suggestion.text.isEmpty && suggestion.text.count <= AgentRuntimeSuggestion.maxTextLength)
                #expect(suggestion.turnID.map { $0.hasPrefix(turnPrefix) } ?? true)
            default:
                break
            }
        }
    }

    @Test func scenariosCoverEveryEventTypeAndItemKind() throws {
        var types = Set<AgentRuntimeEventType>()
        var kinds = Set<AgentItemKind>()
        for name in Self.scenarios {
            for event in try Self.events(name) {
                types.insert(event.type)
                if case .itemUpserted(let item) = event.body { kinds.insert(item.kind) }
            }
        }
        #expect(types.isSuperset(of: AgentRuntimeEventType.knownCases))
        #expect(kinds == Set(AgentItemKind.knownCases))
    }

    @Test func statusRowFixtureRoundTrips() throws {
        let result = try Self.roundTrip(AgentSessionStatus.self, Self.fixture("status-row"))
        #expect(result.original == result.reencoded)
        let row = result.value
        #expect(row.runStatus == .waiting)
        #expect(row.pendingRequest?.kind == .command)
        #expect(row.pendingRequest?.responseCapability == .live(supportsFeedback: true))
        #expect(row.lastErrorClass == .usageLimit)
        #expect(row.runningSubagents == 0)
        #expect(row.backgroundTasks.map(\.taskID) == ["bnteuyrlu", "bqx595gla"])
        #expect(row.backgroundTasks.map(\.kind) == [.shell, .monitor])
        #expect(row.backgroundTasks.last?.parentTaskID == "a7d6c3dd1a28e6929")
        // The shell keeps the session working; the Monitor alone wouldn't.
        #expect(row.isWorkingInBackground)
        // The latest session.started's, for a reader that joins late (crow#1868).
        #expect(row.harness == .claude)
        #expect(row.capabilities == .claude)
    }

    // MARK: - Unknown values

    @Test func unknownEventTypeDecodesToUnknownAndRoundTrips() throws {
        let events = try Self.events("unknown-event")
        let unknown = try #require(events.first { !$0.type.isKnown })
        guard case .unknown(let type, let raw) = unknown.body else {
            Issue.record("expected .unknown, got \(unknown.body)")
            return
        }
        #expect(type == "checkpoint.created")
        #expect(raw["checkpoint_id"] == .string("cp_01"))
        #expect(raw["note"] == .null)
        #expect(unknown.seq != nil && unknown.sessionSeq != nil)

        let reencoded = try Self.json(JSONEncoder().encode(unknown))
        let original = try Self.json(Self.fixture("unknown-event"))
        guard case .array(let all) = original else {
            Issue.record("unknown-event.json is not an array")
            return
        }
        #expect(all.contains(reencoded))
    }

    @Test func unknownEnumValuesDecodeToUnknownAndRoundTrip() throws {
        let session = "5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21"
        let lines = [
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"item.upserted","payload":{"item_id":"item:claude:toolu_X","turn_id":"turn:claude:u1","kind":"proposed_plan","status":"paused","tool_kind":"notebook","delivery":"later","todos":[{"content":"a","status":"blocked"}]}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"turn.completed","payload":{"turn_id":"turn:claude:u1","status":"rolled_back","failure":{"class":"quota_exceeded","message":"m"},"usage":{"total_input_tokens":1,"output_tokens":2},"duration_ms":3}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"request.opened","payload":{"request_id":"request:claude:toolu_X","turn_id":"turn:claude:u1","kind":"auth_refresh","status":"superseded","response_capability":{"type":"deferred","until":"later"},"created_at":"2026-12-08T19:00:00.000Z","decision":"accept_once","offered_decisions":["accept","accept_once"]}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"session.ended","payload":{"reason":"upgraded"}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"notice","payload":{"level":"debug","code":"c","text":"t"}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"item.delta","payload":{"item_id":"item:claude:m#0","turn_id":"turn:claude:u1","stream":"plan","text":"x"}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"usage.updated","payload":{"rate_limits":[{"window":"daily","status":"throttled"}]}}"#,
        ]
        for line in lines {
            let result = try Self.roundTrip(AgentRuntimeEvent.self, Data(line.utf8))
            #expect(result.original == result.reencoded, "changed in a round trip: \(line)")
        }

        let item = try JSONDecoder().decode(AgentRuntimeEvent.self, from: Data(lines[0].utf8))
        guard case .itemUpserted(let i) = item.body else { Issue.record("not an item"); return }
        #expect(i.kind == .unknown("proposed_plan"))
        #expect(i.status == .unknown("paused"))
        #expect(i.toolKind == .unknown("notebook"))
        #expect(i.delivery == .unknown("later"))
        #expect(i.todos?.first?.status == .unknown("blocked"))
        #expect(!i.kind.isKnown && !i.status.isKnown)

        let turn = try JSONDecoder().decode(AgentRuntimeEvent.self, from: Data(lines[1].utf8))
        guard case .turnCompleted(let t) = turn.body else { Issue.record("not a turn"); return }
        #expect(t.status == .unknown("rolled_back"))
        #expect(!t.status.isTerminal)
        #expect(t.failure?.failureClass == .unknown("quota_exceeded"))

        let request = try JSONDecoder().decode(AgentRuntimeEvent.self, from: Data(lines[2].utf8))
        guard case .requestOpened(let r) = request.body else { Issue.record("not a request"); return }
        #expect(r.kind == .unknown("auth_refresh"))
        #expect(r.status == .unknown("superseded"))
        #expect(r.decision == .unknown("accept_once"))
        #expect(r.offeredDecisions == [.accept, .unknown("accept_once")])
        #expect(r.responseCapability.type == .unknown("deferred"))
        if case .unknown(_, let raw) = r.responseCapability {
            #expect(raw["until"] == .string("later"))
        } else {
            Issue.record("expected an unknown response capability")
        }

        let ended = try JSONDecoder().decode(AgentRuntimeEvent.self, from: Data(lines[3].utf8))
        #expect(ended.body == .sessionEnded(.init(reason: .unknown("upgraded"))))

        let capabilities = #"{"turns":{"supports_interrupt":true,"supports_active_steering":true,"supports_queued_messages":true,"terminal_status_quality":"partial"},"streaming":{"streams_assistant_text":true,"streams_reasoning":true},"tools":{"exposes_tool_item_ids":true,"emits_tool_started":true,"emits_tool_completed":true,"emits_tool_output":true},"approvals":{"supports_command_approval":true,"supports_file_read_approval":true,"supports_file_change_approval":true,"approval_callbacks_are_live_only":true},"planning":{"emits_todo_list":true,"supports_structured_questions":true,"emits_proposed_plan":false},"subagents":{"supports_subagents":true,"emits_subagent_lifecycle":true},"input":{"images_as_content_blocks":true},"checkpointing":{"supported":false}}"#
        let caps = try Self.roundTrip(AgentRuntimeCapabilities.self, Data(capabilities.utf8))
        #expect(caps.value.turns.terminalStatusQuality == .unknown("partial"))
        #expect(caps.original == caps.reencoded)
        // Stored before components (crow#1638): none, and still none once re-encoded.
        #expect(caps.value.components == nil && !caps.value.showsComponents)

        // Codex is known since crow#1868, OpenCode since crow#2036; a harness this build doesn't know
        // still reads, and writes back as it came.
        let codex = try JSONDecoder().decode(AgentRuntimeHarness.self, from: Data(#""codex""#.utf8))
        #expect(codex == .codex && codex.isKnown)
        let opencode = try JSONDecoder().decode(AgentRuntimeHarness.self, from: Data(#""opencode""#.utf8))
        #expect(opencode == .opencode && opencode.isKnown)
        let harness = try JSONDecoder().decode(AgentRuntimeHarness.self, from: Data(#""later""#.utf8))
        #expect(harness == .unknown("later"))
        #expect(String(decoding: try JSONEncoder().encode(harness), as: UTF8.self) == #""later""#)
        #expect(AgentRuntimeCapabilities.known(for: harness) == nil)
    }

    /// `unknown` is a real failure class, distinct from a class this build
    /// does not know.
    @Test func theUnknownFailureClassIsKnown() throws {
        let decoded = try JSONDecoder().decode(AgentFailureClass.self, from: Data(#""unknown""#.utf8))
        #expect(decoded == .unclassified)
        #expect(decoded.isKnown)
        #expect(String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self) == #""unknown""#)
    }

    // MARK: - Optional and required fields

    @Test func optionalFieldsMayBeMissing() throws {
        let session = "5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21"
        let capabilities = String(decoding: try Self.fixture("capabilities-claude"), as: UTF8.self)
        let lines = [
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"session.started","payload":{"conversation_id":"c","harness":"claude","capabilities":\#(capabilities)}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"session.ended","payload":{"reason":"stopped"}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"turn.started","payload":{"turn_id":"turn:claude:u1","status":"running"}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"turn.completed","payload":{"turn_id":"turn:claude:u1","status":"completed","usage":{"total_input_tokens":1,"output_tokens":2},"duration_ms":3}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"item.upserted","payload":{"item_id":"item:claude:m#0","turn_id":"turn:claude:u1","kind":"assistant_message","status":"running"}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"item.delta","payload":{"item_id":"item:claude:m#0","turn_id":"turn:claude:u1","stream":"text","text":"x"}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"request.opened","payload":{"request_id":"request:claude:t","turn_id":"turn:claude:u1","kind":"permission","status":"pending","response_capability":{"type":"live"},"created_at":"2026-12-08T19:00:00.000Z"}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"usage.updated","payload":{"rate_limits_available":false}}"#,
            #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"notice","payload":{"level":"info","code":"compacted","text":"Conversation compacted."}}"#,
        ]
        for line in lines {
            let result = try Self.roundTrip(AgentRuntimeEvent.self, Data(line.utf8))
            // Absent stays absent: nothing is re-encoded as null.
            #expect(result.original == result.reencoded, "changed in a round trip: \(line)")
            #expect(result.value.runnerSeq == nil && result.value.seq == nil && result.value.sessionSeq == nil)
        }

        let started = try JSONDecoder().decode(AgentRuntimeEvent.self, from: Data(lines[0].utf8))
        guard case .sessionStarted(let s) = started.body else { Issue.record("not session.started"); return }
        #expect(s.model == nil && s.permissionMode == nil && s.cwd == nil)
        #expect(s.harnessVersion == nil && s.sdkVersion == nil && s.apiKeySource == nil)

        let item = try JSONDecoder().decode(AgentRuntimeEvent.self, from: Data(lines[4].utf8))
        guard case .itemUpserted(let i) = item.body else { Issue.record("not an item"); return }
        #expect(i.parentItemID == nil && i.text == nil && i.toolName == nil && i.input == nil)

        let request = try JSONDecoder().decode(AgentRuntimeEvent.self, from: Data(lines[6].utf8))
        guard case .requestOpened(let r) = request.body else { Issue.record("not a request"); return }
        #expect(r.responseCapability == .live(supportsFeedback: nil))
        #expect(r.itemID == nil && r.resolvedAt == nil && r.decision == nil && r.answers == nil)

        let row = try JSONDecoder().decode(
            AgentSessionStatus.self,
            from: Data(#"{"session_id":"\#(session)","running_subagents":0}"#.utf8)
        )
        #expect(row == AgentSessionStatus(sessionID: try #require(UUID(uuidString: session))))
        // No live tasks: the row is written without `background_tasks`, as
        // a row stored before crow#1696 was. No harness yet: without
        // `harness` and `capabilities`, as one stored before crow#1868 was.
        let encoded = try #require(String(data: try JSONEncoder().encode(row), encoding: .utf8))
        #expect(!encoded.contains("background_tasks"))
        #expect(row.harness == nil && row.capabilities == nil)
        #expect(!encoded.contains("harness") && !encoded.contains("capabilities"))
    }

    @Test func aMissingRequiredFieldThrows() {
        let session = "5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21"
        let noKind = #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"item.upserted","payload":{"item_id":"item:claude:x","turn_id":"turn:claude:u1","status":"running"}}"#
        let noPayload = #"{"v":1,"session_id":"\#(session)","at":"2026-12-08T19:00:00.000Z","type":"checkpoint.created"}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(AgentRuntimeEvent.self, from: Data(noKind.utf8))
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(AgentRuntimeEvent.self, from: Data(noPayload.utf8))
        }
    }

    @Test func jsonValuesKeepTheirType() throws {
        let value = try Self.json(#"[true, 1, 1.5, "1", null, {"a": [false]}]"#)
        #expect(value == .array([
            .bool(true), .number(1), .number(1.5), .string("1"), .null,
            .object(["a": .array([.bool(false)])]),
        ]))
    }

    // MARK: - Ids

    @Test func idsAreDeterministic() {
        let toolUse = "toolu_01ApproveGit1"
        let message = "msg_01TextOnlyA1"
        let uuid = "6b1f2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"

        #expect(AgentRuntimeID.item(native: toolUse) == "item:claude:toolu_01ApproveGit1")
        #expect(AgentRuntimeID.item(native: uuid) == "item:claude:\(uuid)")
        #expect(AgentRuntimeID.block(messageID: message, blockIndex: 2) == "item:claude:msg_01TextOnlyA1#2")
        #expect(AgentRuntimeID.todoList(toolUseID: toolUse) == "item:claude:toolu_01ApproveGit1#todo_list")
        #expect(AgentRuntimeID.turn(userMessageUUID: uuid) == "turn:claude:\(uuid)")
        #expect(AgentRuntimeID.request(toolUseID: toolUse) == "request:claude:toolu_01ApproveGit1")

        // Same input, same id, every time.
        for _ in 0..<3 {
            #expect(AgentRuntimeID.item(native: toolUse) == AgentRuntimeID.item(native: toolUse))
            #expect(AgentRuntimeID.block(messageID: message, blockIndex: 0)
                == AgentRuntimeID.block(messageID: message, blockIndex: 0))
            #expect(AgentRuntimeID.turn(userMessageUUID: uuid) == AgentRuntimeID.turn(userMessageUUID: uuid))
            #expect(AgentRuntimeID.request(toolUseID: toolUse) == AgentRuntimeID.request(toolUseID: toolUse))
        }

        // Different inputs never collide.
        #expect(AgentRuntimeID.block(messageID: message, blockIndex: 0)
            != AgentRuntimeID.block(messageID: message, blockIndex: 1))
        #expect(AgentRuntimeID.item(native: toolUse) != AgentRuntimeID.todoList(toolUseID: toolUse))
        #expect(AgentRuntimeID.item(native: uuid) != AgentRuntimeID.turn(userMessageUUID: uuid))
        // Native ids are used as given: no case folding.
        #expect(AgentRuntimeID.turn(userMessageUUID: uuid.uppercased()) != AgentRuntimeID.turn(userMessageUUID: uuid))
        // The harness is part of every id.
        #expect(AgentRuntimeID.item(native: toolUse, harness: .codex) == "item:codex:toolu_01ApproveGit1")
        #expect(AgentRuntimeID.item(native: toolUse, harness: .codex) != AgentRuntimeID.item(native: toolUse))
    }

    @Test func codexIdsAreDeterministic() {
        let thread = "019f3b2a-a001-7000-8000-00000000c0d1"
        let turn = "019f3b2a-a101-7000-8000-0000000071c0"
        typealias Codex = AgentRuntimeID.Codex

        #expect(Codex.turn(turnID: turn) == "turn:codex:\(turn)")
        #expect(Codex.item(threadID: thread, itemID: "call_1") == "item:codex:\(thread):call_1")
        #expect(Codex.file(threadID: thread, itemID: "call_1", index: 0) == "item:codex:\(thread):call_1")
        #expect(Codex.file(threadID: thread, itemID: "call_1", index: 2) == "item:codex:\(thread):call_1#2")
        #expect(Codex.todoList(threadID: thread, turnID: turn) == "item:codex:\(thread):\(turn)#todo_list")
        #expect(Codex.request(threadID: thread, itemID: "call_1") == "request:codex:\(thread):call_1")
        #expect(Codex.request(threadID: thread, itemID: "call_1", approvalID: "ap_2") == "request:codex:\(thread):call_1#ap_2")
        #expect(Codex.request(threadID: thread, itemID: "call_1", approvalID: "") == Codex.request(threadID: thread, itemID: "call_1"))

        // The thread is part of an item's id: a subagent's thread never collides with its parent's.
        #expect(Codex.item(threadID: thread, itemID: "msg_1") != Codex.item(threadID: "\(thread)-child", itemID: "msg_1"))
        // Never one of Claude's.
        #expect(Codex.turn(turnID: turn) != AgentRuntimeID.turn(userMessageUUID: turn))
    }

    /// OpenCode's forms (crow#2036), and the runner's goldens name things the same way.
    @Test func opencodeIdsAreDeterministic() throws {
        typealias OpenCode = AgentRuntimeID.OpenCode
        #expect(OpenCode.turn(nativeID: "c1") == "turn:opencode:c1")
        #expect(OpenCode.item(sessionID: "ses_a", nativeID: "c1") == "item:opencode:ses_a:c1")
        #expect(OpenCode.call(sessionID: "ses_a", messageID: "msg_b", callID: "call_1") == "item:opencode:ses_a:msg_b:call_1")
        #expect(OpenCode.request(nativeID: "per_1") == "request:opencode:per_1")

        let events = try Self.events("opencode-patch")
        let session = try #require(events.lazy.compactMap { event -> String? in
            if case .sessionStarted(let started) = event.body { return started.conversationID }
            return nil
        }.first)
        let items = events.compactMap { event -> AgentRuntimeItem? in
            if case .itemUpserted(let item) = event.body { return item }
            return nil
        }
        let message = try #require(items.first { $0.kind == .userMessage })
        let command = String(message.turnID.dropFirst(OpenCode.turn(nativeID: "").count))
        #expect(message.itemID == OpenCode.item(sessionID: session, nativeID: command))
        // One call per file of the patch: the first with the call's own id, the next numbered.
        let edits = Set(items.filter { $0.toolKind == .fileChange }.map(\.itemID))
        let first = try #require(edits.min { $0.count < $1.count })
        #expect(first.hasPrefix(OpenCode.item(sessionID: session, nativeID: "")))
        #expect(edits == [first, AgentRuntimeID.file(first, index: 1)])
    }

    /// crow#1873: a change's later files add `#<index>` to the first file's
    /// id, and only those read as its other files.
    @Test func aChangesOtherFilesAreNamedFromItsFirst() {
        let first = AgentRuntimeID.Codex.item(threadID: "th", itemID: "call_patch")
        #expect(AgentRuntimeID.file(first, index: 0) == first)
        #expect(AgentRuntimeID.file(first, index: 12) == "\(first)#12")
        #expect(AgentRuntimeID.isOtherFile("\(first)#1", of: first))
        #expect(AgentRuntimeID.isOtherFile("\(first)#12", of: first))
        for id in [first, "\(first)#0", "\(first)#01", "\(first)#", "\(first)#todo_list", "\(first)#1x",
                   "\(first)x#1", AgentRuntimeID.todoList(toolUseID: "call_patch")] {
            #expect(!AgentRuntimeID.isOtherFile(id, of: first), "\(id)")
        }
    }

    @Test func fixtureIdsAreTheDerivedIds() throws {
        // The approval scenario's ids are exactly what AgentRuntimeID builds.
        let events = try Self.events("approval-always-allow")
        let request = try #require(events.compactMap { event -> AgentRuntimeRequest? in
            if case .requestOpened(let r) = event.body { return r } else { return nil }
        }.first)
        #expect(request.requestID == AgentRuntimeID.request(toolUseID: "toolu_01ApproveGit1"))
        #expect(request.itemID == AgentRuntimeID.item(native: "toolu_01ApproveGit1"))
        #expect(request.turnID == AgentRuntimeID.turn(userMessageUUID: "0a1b2c3d-5555-4a6b-8c7d-000000000006"))
    }

    @Test func codexFixtureIdsAreTheDerivedIds() throws {
        typealias Codex = AgentRuntimeID.Codex
        func items(_ name: String) throws -> [AgentRuntimeItem] {
            try Self.events(name).compactMap { event in
                if case .itemUpserted(let item) = event.body { return item } else { return nil }
            }
        }
        /// The thread a recording ran on: the session's conversation id.
        func thread(_ name: String) throws -> String {
            let started = try Self.events(name).compactMap { event -> AgentRuntimeSessionStarted? in
                if case .sessionStarted(let started) = event.body { return started } else { return nil }
            }
            return try #require(started.first?.conversationID)
        }
        // The plan scenario: a turn by Codex's id, the user's item by the
        // command id crowd sent (the recorder's, scenario 6), the plan by its turn.
        let planThread = try thread("codex-plan-update")
        let plan = try items("codex-plan-update")
        let turnID = try #require(plan.first?.turnID)
        let turnPrefix = Codex.turn(turnID: "")
        #expect(turnID.hasPrefix(turnPrefix))
        let turn = String(turnID.dropFirst(turnPrefix.count))
        #expect(!turn.isEmpty)
        #expect(plan.first?.itemID == Codex.item(threadID: planThread, itemID: "0c0de000-1870-4000-8000-000000000060"))
        #expect(plan.contains { $0.kind == .todoList && $0.itemID == Codex.todoList(threadID: planThread, turnID: turn) })
        // The edit scenario: one call per file of one patch, the first with
        // the item's own id, the others numbered.
        let editThread = try thread("codex-multi-file-edit")
        let edits = try items("codex-multi-file-edit").filter { $0.toolKind == .fileChange }
        let first = try #require(edits.first?.itemID)
        let itemPrefix = Codex.item(threadID: editThread, itemID: "")
        #expect(first.hasPrefix(itemPrefix))
        let patch = String(first.dropFirst(itemPrefix.count))
        #expect(Set(edits.map(\.itemID)) == Set((0..<3).map { Codex.file(threadID: editThread, itemID: patch, index: $0) }))
    }

    // MARK: - Capabilities

    @Test func claudeCapabilitiesEqualTheFixture() throws {
        let data = try Self.fixture("capabilities-claude")
        #expect(try JSONDecoder().decode(AgentRuntimeCapabilities.self, from: data) == .claude)
        #expect(try Self.json(JSONEncoder().encode(AgentRuntimeCapabilities.claude)) == Self.json(data))
    }

    /// v1 defers plan cards and checkpoints; everything else is on.
    @Test func claudeHasEverythingButPlanCardsAndCheckpoints() throws {
        guard case .object(let groups) = try Self.json(JSONEncoder().encode(AgentRuntimeCapabilities.claude)) else {
            Issue.record("capabilities are not an object")
            return
        }
        var off: [String] = []
        for (group, flags) in groups {
            guard case .object(let fields) = flags else { continue }
            for (field, value) in fields where value == .bool(false) {
                off.append("\(group).\(field)")
            }
        }
        #expect(off.sorted() == ["checkpointing.supported", "planning.emits_proposed_plan"])
        #expect(AgentRuntimeCapabilities.claude.turns.terminalStatusQuality == .strong)
    }

    @Test func codexCapabilitiesEqualTheFixture() throws {
        let data = try Self.fixture("capabilities-codex")
        #expect(try JSONDecoder().decode(AgentRuntimeCapabilities.self, from: data) == .codex)
        #expect(try Self.json(JSONEncoder().encode(AgentRuntimeCapabilities.codex)) == Self.json(data))
    }

    /// Codex's starting set (crow#1868): Claude's, less file-read approvals
    /// and components, with plan cards and checkpoints off for both.
    @Test func codexHasClaudesSetLessFileReadApprovalsAndComponents() throws {
        guard case .object(let groups) = try Self.json(JSONEncoder().encode(AgentRuntimeCapabilities.codex)) else {
            Issue.record("capabilities are not an object")
            return
        }
        var off: [String] = []
        for (group, flags) in groups {
            guard case .object(let fields) = flags else { continue }
            for (field, value) in fields where value == .bool(false) {
                off.append("\(group).\(field)")
            }
        }
        #expect(off.sorted() == [
            "approvals.supports_file_read_approval", "checkpointing.supported", "components.supported",
            "planning.emits_proposed_plan",
        ])
        #expect(AgentRuntimeCapabilities.codex.turns.terminalStatusQuality == .strong)
        #expect(!AgentRuntimeCapabilities.codex.showsComponents)
    }

    @Test func opencodeCapabilitiesEqualTheFixture() throws {
        let data = try Self.fixture("capabilities-opencode")
        #expect(try JSONDecoder().decode(AgentRuntimeCapabilities.self, from: data) == .opencode)
        #expect(try Self.json(JSONEncoder().encode(AgentRuntimeCapabilities.opencode)) == Self.json(data))
        // Claude's, less the task list and components (crow#2036).
        var claudes = AgentRuntimeCapabilities.claude
        claudes.planning.emitsTodoList = false
        claudes.components = .init(supported: false)
        #expect(AgentRuntimeCapabilities.opencode == claudes)
    }

    @Test func grokCapabilitiesEqualTheFixture() throws {
        let data = try Self.fixture("capabilities-grok")
        #expect(try JSONDecoder().decode(AgentRuntimeCapabilities.self, from: data) == .grok)
        #expect(try Self.json(JSONEncoder().encode(AgentRuntimeCapabilities.grok)) == Self.json(data))
        // Claude's, less what Grok can't do over its protocol (crow#2042).
        var claudes = AgentRuntimeCapabilities.claude
        claudes.approvals.supportsFileReadApproval = false
        claudes.planning.emitsProposedPlan = false
        claudes.components = .init(supported: false)
        #expect(AgentRuntimeCapabilities.grok == claudes)
    }

    @Test func antigravityCapabilitiesEqualTheFixture() throws {
        let data = try Self.fixture("capabilities-antigravity")
        #expect(try JSONDecoder().decode(AgentRuntimeCapabilities.self, from: data) == .antigravity)
        #expect(try Self.json(JSONEncoder().encode(AgentRuntimeCapabilities.antigravity)) == Self.json(data))
        // Claude's, less what `agy` doesn't send (crow#2044).
        var claudes = AgentRuntimeCapabilities.claude
        claudes.turns.terminalStatusQuality = .weak
        claudes.streaming.streamsReasoning = false
        claudes.planning.emitsTodoList = false
        claudes.planning.emitsProposedPlan = false
        claudes.subagents.emitsSubagentLifecycle = false
        claudes.components = .init(supported: false)
        #expect(AgentRuntimeCapabilities.antigravity == claudes)
    }

    @Test func everyKnownHarnessHasACapabilitySet() {
        #expect(AgentRuntimeCapabilities.known(for: .claude) == .claude)
        #expect(AgentRuntimeCapabilities.known(for: .codex) == .codex)
        #expect(AgentRuntimeCapabilities.known(for: .opencode) == .opencode)
        #expect(AgentRuntimeCapabilities.known(for: .grok) == .grok)
        #expect(AgentRuntimeCapabilities.known(for: .antigravity) == .antigravity)
        for harness in AgentRuntimeHarness.knownCases {
            #expect(AgentRuntimeCapabilities.known(for: harness) != nil, "\(harness.rawValue) has no set")
        }
    }

    // MARK: - schema.json

    /// Every open enum, by the `$defs` name `schema.json` lists it under.
    static let enumsBySchemaName: [String: [String]] = [
        "event_type": AgentRuntimeEventType.knownCases.map(\.rawValue),
        "harness": AgentRuntimeHarness.knownCases.map(\.rawValue),
        "session_end_reason": AgentSessionEndReason.knownCases.map(\.rawValue),
        "notice_level": AgentNoticeLevel.knownCases.map(\.rawValue),
        "rate_limit_status": AgentRateLimitStatus.knownCases.map(\.rawValue),
        "run_status": AgentRunStatus.knownCases.map(\.rawValue),
        "failure_class": AgentFailureClass.knownCases.map(\.rawValue),
        "item_kind": AgentItemKind.knownCases.map(\.rawValue),
        "item_status": AgentItemStatus.knownCases.map(\.rawValue),
        "tool_kind": AgentToolKind.knownCases.map(\.rawValue),
        "message_delivery": AgentMessageDelivery.knownCases.map(\.rawValue),
        "todo_status": AgentTodoStatus.knownCases.map(\.rawValue),
        "item_delta_stream": AgentItemDeltaStream.knownCases.map(\.rawValue),
        "request_kind": AgentRequestKind.knownCases.map(\.rawValue),
        "request_status": AgentRequestStatus.knownCases.map(\.rawValue),
        "request_decision": AgentRequestDecision.knownCases.map(\.rawValue),
        "response_capability_type": AgentResponseCapabilityType.knownCases.map(\.rawValue),
        "terminal_status_quality": AgentTerminalStatusQuality.knownCases.map(\.rawValue),
        "component_status": AgentComponentStatus.knownCases.map(\.rawValue),
        "task_kind": AgentTaskKind.knownCases.map(\.rawValue),
        "task_status": AgentTaskStatus.knownCases.map(\.rawValue),
        "turn_cause_kind": AgentTurnCauseKind.knownCases.map(\.rawValue),
    ]

    @Test func everyEnumMatchesTheSchema() throws {
        let schema = try Self.json(Self.fixture("schema"))
        #expect(schema["$schema"] == .string("https://json-schema.org/draft/2020-12/schema"))
        guard case .object(let defs) = try #require(schema["$defs"]) else {
            Issue.record("schema.json has no $defs object")
            return
        }
        var schemaEnums: [String: [String]] = [:]
        for (name, def) in defs {
            guard case .array(let values) = def["enum"] else { continue }
            schemaEnums[name] = values.compactMap(\.stringValue)
        }
        // No enum in the schema without a Swift twin, and the reverse.
        #expect(Set(schemaEnums.keys) == Set(Self.enumsBySchemaName.keys))
        for (name, swiftValues) in Self.enumsBySchemaName {
            #expect(schemaEnums[name] == swiftValues, "\(name): schema and Swift differ")
        }
        // The response capability's object shapes use the same type names.
        guard case .array(let shapes) = defs["response_capability"]?["oneOf"] else {
            Issue.record("response_capability has no oneOf")
            return
        }
        let shapeTypes = shapes.compactMap { $0["properties"]?["type"]?["const"]?.stringValue }
        #expect(shapeTypes == AgentResponseCapabilityType.knownCases.map(\.rawValue))
    }

    @Test func schemaListsEveryEventTypesPayload() throws {
        let schema = try Self.json(Self.fixture("schema"))
        guard case .array(let rules) = schema["$defs"]?["event"]?["allOf"] else {
            Issue.record("event has no allOf")
            return
        }
        let typed = rules.compactMap { $0["if"]?["properties"]?["type"]?["const"]?.stringValue }
        #expect(typed == AgentRuntimeEventType.knownCases.map(\.rawValue))
    }
}
