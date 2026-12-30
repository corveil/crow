import Foundation
import Testing
@testable import CrowCore

/// Review follow-ups on the runtime contract (CROW-1613): every fixture
/// checked against `schema.json` in Swift, the schema and the Swift types
/// kept field-for-field, block ids that never collide, and the size-cap rule.
extension AgentRuntimeContractTests {
    static func validator() throws -> AgentRuntimeSchemaValidator {
        AgentRuntimeSchemaValidator(root: try json(fixture("schema")))
    }

    static func encoded<T: Encodable>(_ value: T) throws -> AgentRuntimeJSON {
        try json(JSONEncoder().encode(value))
    }

    // MARK: - schema.json, in Swift

    /// Every scenario a producer could emit validates. `unknown-event` is the
    /// one that must not: it holds a type this version doesn't define.
    @Test(arguments: AgentRuntimeContractTests.scenarios.filter { $0 != "unknown-event" })
    func scenarioValidatesAgainstTheSchema(_ name: String) throws {
        let validator = try Self.validator()
        guard case .array(let events) = try Self.json(Self.fixture(name)) else {
            Issue.record("\(name) is not an array")
            return
        }
        for (index, event) in events.enumerated() {
            let errors = validator.errors(event)
            #expect(errors.isEmpty, "\(name) event \(index): \(errors)")
        }
    }

    @Test func capabilitiesAndStatusRowValidateAgainstTheSchema() throws {
        let validator = try Self.validator()
        #expect(validator.errors(try Self.json(Self.fixture("capabilities-claude")), against: "capabilities").isEmpty)
        #expect(validator.errors(try Self.json(Self.fixture("capabilities-codex")), against: "capabilities").isEmpty)
        #expect(validator.errors(try Self.json(Self.fixture("capabilities-opencode")), against: "capabilities").isEmpty)
        #expect(validator.errors(try Self.json(Self.fixture("capabilities-grok")), against: "capabilities").isEmpty)
        #expect(validator.errors(try Self.json(Self.fixture("capabilities-antigravity")), against: "capabilities").isEmpty)
        #expect(validator.errors(try Self.json(Self.fixture("status-row")), against: "session_status").isEmpty)
    }

    /// The validator is not vacuous: it rejects what a careless producer
    /// would write.
    @Test func theSchemaRejectsMalformedEvents() throws {
        let validator = try Self.validator()
        guard case .array(let unknownEvents) = try Self.json(Self.fixture("unknown-event")) else {
            Issue.record("unknown-event.json is not an array")
            return
        }
        #expect(unknownEvents.contains { !validator.errors($0).isEmpty })

        guard case .array(let events) = try Self.json(Self.fixture("thinking-and-bash")),
              case .object(let completed) = events.last,
              case .object(let userItem) = events[1] else {
            Issue.record("thinking-and-bash.json is not as expected")
            return
        }
        #expect(validator.errors(.object(completed)).isEmpty)
        #expect(validator.errors(.object(userItem)).isEmpty)

        func mutated(_ event: [String: AgentRuntimeJSON], _ change: (inout [String: AgentRuntimeJSON]) -> Void)
            -> AgentRuntimeJSON {
            guard case .object(var payload) = event["payload"] else { return .null }
            change(&payload)
            var copy = event
            copy["payload"] = .object(payload)
            return .object(copy)
        }
        let bad: [(String, AgentRuntimeJSON)] = [
            ("an unknown item status", mutated(userItem) { $0["status"] = .string("paused") }),
            ("an id in another form", mutated(userItem) { $0["item_id"] = .string("msg_01:text:0") }),
            ("a key the contract doesn't have", mutated(userItem) { $0["resolved"] = .bool(true) }),
            ("a missing kind", mutated(userItem) { $0["kind"] = nil }),
            ("a null optional", mutated(userItem) { $0["parent_item_id"] = .null }),
            ("the provider's usage key", mutated(completed) {
                guard case .object(var usage) = $0["usage"] else { return }
                usage["input_tokens"] = usage.removeValue(forKey: "total_input_tokens")
                $0["usage"] = .object(usage)
            }),
        ]
        for (label, event) in bad {
            #expect(!validator.errors(event).isEmpty, "accepted \(label)")
        }
        var wrongType = completed
        wrongType["type"] = .string("turn.complete")
        #expect(!validator.errors(.object(wrongType)).isEmpty)
    }

    /// One value of each type with every optional field set: it validates, and
    /// it has exactly the properties the schema lists, so a field added to,
    /// renamed in or dropped from one side fails here.
    @Test func everyTypeMatchesTheSchemaFieldForField() throws {
        let validator = try Self.validator()
        let session = try #require(UUID(uuidString: "5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21"))
        let at = "2026-12-08T19:00:00.000Z"
        let turn = "turn:claude:6b1f2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
        let item = "item:claude:toolu_01Full"
        let request = "request:claude:toolu_01Full"

        let failure = AgentRuntimeFailure(
            failureClass: .usageLimit, message: "Limit reached.", code: "rate_limit_error",
            retryable: false, resetAt: at
        )
        let usage = AgentRuntimeTurnUsage(
            totalInputTokens: 10, cacheReadInputTokens: 6, cacheCreationInputTokens: 2,
            outputTokens: 4, reasoningOutputTokens: 1
        )
        let image = AgentRuntimeImageRef(
            mediaType: "image/png", byteLength: 10, sha256: String(repeating: "a", count: 64), name: "shot.png")
        let todo = AgentRuntimeTodo(content: "Do it", status: .inProgress, activeForm: "Doing it")
        let button = AgentRuntimeComponent.Button(label: "Hold", message: "Hold PR #1 in the CI queue.")
        let componentRow = AgentRuntimeComponent.Row(id: "pr-1", text: "#1 Fix it", status: .running, buttons: [button])
        let component = AgentRuntimeComponent(key: "ci-queue", title: "CI queue", rows: [componentRow], buttons: [button])
        let fullItem = AgentRuntimeItem(
            itemID: item, turnID: turn, parentItemID: "item:claude:toolu_01Parent",
            kind: .toolCall, status: .completed, startedAt: at, completedAt: at,
            text: "t", delivery: .steer, images: [image], toolName: "Bash", toolKind: .command,
            input: .object(["command": .string("ls")]), outputText: "o", isError: false,
            inputTruncated: true, outputTruncated: true,
            result: .object([
                "type": .string("command"), "stdout": .string("o"), "stderr": .string(""), "interrupted": .bool(false),
            ]),
            resultTruncated: true, todos: [todo], component: component, progress: "Scanning 12 of 30"
        )
        let option = AgentRuntimeQuestionOption(label: "Yes", description: "Do it")
        let question = AgentRuntimeQuestion(
            id: "q1", header: "H", question: "Q?", multiSelect: true, options: [option], defaultAnswer: ["A"], required: true)
        let fullRequest = AgentRuntimeRequest(
            requestID: request, itemID: item, turnID: turn, kind: .userInput, status: .resolved,
            responseCapability: .live(supportsFeedback: true), createdAt: at, resolvedAt: at,
            toolName: "AskUserQuestion", reason: "r", command: "git push", cwd: "/w", blockedPath: "/tmp/x",
            offeredDecisions: [.accept, .decline], questions: [question], decision: .accept,
            feedback: "f", answers: ["q1": ["Yes"]]
        )
        let rateLimit = AgentRuntimeRateLimit(
            window: "five_hour", status: .warning, usedPercent: 80, resetsAt: at, observedAt: at)
        let context = AgentRuntimeContextUsage(usedTokens: 100, windowTokens: 200)
        let notice = AgentRuntimeNotice(
            level: .warning, code: "api_retry", text: "Retrying.", turnID: turn, data: .object(["attempt": .number(2)])
        )
        let pending = AgentPendingRequestSummary(
            requestID: request, kind: .command, toolName: "Bash", createdAt: at,
            responseCapability: .message
        )

        let cases: [(String, AgentRuntimeJSON)] = [
            ("event", try Self.encoded(AgentRuntimeEvent(
                sessionID: session, runnerSeq: 1, seq: 2, sessionSeq: 3, at: at, body: .notice(notice)
            ))),
            ("session_started", try Self.encoded(AgentRuntimeSessionStarted(
                conversationID: "c", harness: .claude, model: "m", permissionMode: "default", cwd: "/w",
                harnessVersion: "2.1.332", sdkVersion: "0.3.332", apiKeySource: "none", capabilities: .claude
            ))),
            ("session_ended", try Self.encoded(AgentRuntimeSessionEnded(reason: .crashed, exitCode: 1))),
            ("turn_started", try Self.encoded(AgentRuntimeTurnStarted(
                turnID: turn, status: .running, userItemID: "item:claude:6b1f2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d",
                imported: true,
                cause: AgentRuntimeTurnCause(kind: .taskNotification, taskID: "bnteuyrlu")
            ))),
            ("turn_cause", try Self.encoded(AgentRuntimeTurnCause(kind: .taskNotification, taskID: "bnteuyrlu"))),
            ("task", try Self.encoded(AgentRuntimeTask(
                taskID: "bnteuyrlu", runID: "0mxhtypak-970d1dd0", kind: .shell, status: .completed,
                description: "Run the parity gates", itemID: item, parentTaskID: "a7d6c3dd1a28e6929",
                startedAt: at, endedAt: at, summary: "Background command \"Run the parity gates\" completed (exit code 0)",
                usage: AgentRuntimeTaskUsage(totalTokens: 10, toolUses: 1, durationMs: 5), lastToolName: "Bash",
                isBackgrounded: true, ambient: true
            ))),
            ("task_usage", try Self.encoded(AgentRuntimeTaskUsage(totalTokens: 10, toolUses: 1, durationMs: 5))),
            ("turn_completed", try Self.encoded(AgentRuntimeTurnCompleted(
                turnID: turn, status: .failed, failure: failure, usage: usage, durationMs: 5, costUSD: 0.01,
                imported: true, cause: AgentRuntimeTurnCause(kind: .taskNotification)
            ))),
            ("turn_usage", try Self.encoded(usage)),
            ("failure", try Self.encoded(failure)),
            ("item", try Self.encoded(fullItem)),
            ("image_ref", try Self.encoded(image)),
            ("todo", try Self.encoded(todo)),
            ("component", try Self.encoded(component)),
            ("component_row", try Self.encoded(componentRow)),
            ("component_button", try Self.encoded(button)),
            ("item_delta", try Self.encoded(AgentRuntimeItemDelta(
                itemID: "item:claude:msg_01#1", turnID: turn, parentItemID: item, stream: .thinking, text: "x"
            ))),
            ("request", try Self.encoded(fullRequest)),
            ("question", try Self.encoded(question)),
            ("question_option", try Self.encoded(option)),
            ("usage_update", try Self.encoded(AgentRuntimeUsageUpdate(
                turnID: turn, context: context, rateLimits: [rateLimit], rateLimitsAvailable: true
            ))),
            ("context_usage", try Self.encoded(context)),
            ("rate_limit", try Self.encoded(rateLimit)),
            ("notice", try Self.encoded(notice)),
            ("suggestion", try Self.encoded(AgentRuntimeSuggestion(text: "Run the tests", turnID: turn))),
            ("capabilities", try Self.encoded(AgentRuntimeCapabilities.claude)),
            ("session_status", try Self.encoded(AgentSessionStatus(
                sessionID: session, runStatus: .waiting, activeTurnID: turn, activityStartedAt: at,
                doingNow: "Waiting for approval: Bash", pendingRequest: pending, runningSubagents: 1,
                backgroundTasks: [
                    AgentBackgroundTaskSummary(taskID: "a1", kind: .subagent, description: "Survey", startedAt: at),
                    AgentBackgroundTaskSummary(
                        taskID: "b1", kind: .shell, description: "make", startedAt: at, parentTaskID: "a1"),
                ],
                lastErrorClass: .usageLimit, lastError: "e", lastErrorResetAt: at,
                latestTurnCompletedAt: at, promptSuggestion: AgentRuntimeSuggestion(text: "Run the tests", turnID: turn),
                harness: .codex, capabilities: .codex, lastVisitedAt: at
            ))),
            ("pending_request_summary", try Self.encoded(pending)),
        ]
        for (definition, value) in cases {
            let errors = validator.errors(value, against: definition)
            #expect(errors.isEmpty, "\(definition): \(errors)")
            guard case .object(let fields) = value else {
                Issue.record("\(definition) did not encode as an object")
                continue
            }
            #expect(Set(fields.keys) == validator.propertyNames(of: definition), "\(definition): fields differ")
        }

        // The capability groups, one level down.
        guard case .object(let groups) = try Self.encoded(AgentRuntimeCapabilities.claude),
              case .object(let groupSchemas) = validator.definition("capabilities")["properties"] else {
            Issue.record("capabilities are not objects")
            return
        }
        for (group, flags) in groups {
            guard case .object(let fields) = flags, case .object(let properties) = groupSchemas[group]?["properties"] else {
                Issue.record("capabilities.\(group) is not an object")
                continue
            }
            #expect(Set(fields.keys) == Set(properties.keys), "capabilities.\(group): fields differ")
        }

        // Each response capability shape.
        for capability: AgentRequestResponseCapability in [
            .live(supportsFeedback: false), .live(supportsFeedback: nil), .message, .notResumable(reason: "Gone."),
        ] {
            #expect(validator.errors(try Self.encoded(capability), against: "response_capability").isEmpty)
        }
    }

    // MARK: - Block ids

    /// An id names one item: every snapshot and delta for it agrees on its
    /// kind and its parent, in every scenario.
    @Test(arguments: AgentRuntimeContractTests.scenarios)
    func anItemIDNeverChangesKind(_ name: String) throws {
        var kinds: [String: AgentItemKind] = [:]
        var parents: [String: String] = [:]
        func record(_ id: String, _ kind: AgentItemKind, _ parent: String?) {
            if let known = kinds[id] { #expect(known == kind, "\(name): \(id) is both \(known) and \(kind)") }
            kinds[id] = kind
            if let known = parents[id] { #expect(known == (parent ?? ""), "\(name): \(id) changed parent") }
            parents[id] = parent ?? ""
        }
        for event in try Self.events(name) {
            switch event.body {
            case .itemUpserted(let item):
                record(item.itemID, item.kind, item.parentItemID)
            case .itemDelta(let delta):
                record(delta.itemID, delta.stream == .thinking ? .reasoning : .assistantMessage, delta.parentItemID)
            default:
                break
            }
        }
    }

    /// The thinking and the text of one model message: blocks 0 and 1 of the
    /// same message id, two items (its tool use is block 2).
    @Test func thinkingAndTextOfOneMessageAreTwoItems() throws {
        var kinds: [String: AgentItemKind] = [:]
        for event in try Self.events("thinking-and-bash") {
            if case .itemUpserted(let item) = event.body { kinds[item.itemID] = item.kind }
        }
        #expect(kinds[AgentRuntimeID.block(messageID: "msg_01ThinkBash1", blockIndex: 0)] == .reasoning)
        #expect(kinds[AgentRuntimeID.block(messageID: "msg_01ThinkBash1", blockIndex: 1)] == .assistantMessage)
        #expect(kinds[AgentRuntimeID.item(native: "toolu_01ThinkBashRun1")] == .toolCall)
    }

    // MARK: - Version

    @Test func aNewerVersionIsFlagged() throws {
        let line = #"{"v":2,"session_id":"5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21","at":"2026-12-08T19:00:00.000Z","type":"notice","payload":{"level":"info","code":"c","text":"t"}}"#
        let newer = try JSONDecoder().decode(AgentRuntimeEvent.self, from: Data(line.utf8))
        #expect(newer.isNewerThanThisBuild)
        for name in Self.scenarios {
            #expect(try Self.events(name).allSatisfy { !$0.isNewerThanThisBuild })
        }
    }

    // MARK: - Size caps

    @Test func anInputThatFitsIsLeftAlone() {
        let input = AgentRuntimeJSON.object(["command": .string("ls -la"), "timeout": .number(5)])
        let result = AgentRuntimeLimits.cappedToolInput(input, maxBytes: 100)
        #expect(result.input == input)
        #expect(!result.truncated)
    }

    /// Short strings stay whole, every long string gets the same budget, and
    /// the budget is the largest that fits.
    @Test func aCutInputKeepsItsShape() throws {
        let original: [String: AgentRuntimeJSON] = [
            "file_path": .string("/w/a.swift"),
            "old_string": .string(String(repeating: "a", count: 50)),
            "new_string": .string(String(repeating: "b", count: 80)),
            "replace_all": .bool(false),
            "count": .number(3),
            "notes": .array([.string(String(repeating: "c", count: 70)), .null]),
        ]
        let maxBytes = 200
        let result = AgentRuntimeLimits.cappedToolInput(.object(original), maxBytes: maxBytes)
        #expect(result.truncated)
        let cut = try #require(result.input)
        guard case .object(let fields) = cut else {
            Issue.record("the cut input is not an object")
            return
        }
        #expect(Set(fields.keys) == Set(original.keys))
        #expect(fields["file_path"] == original["file_path"])
        #expect(fields["replace_all"] == .bool(false))
        #expect(fields["count"] == .number(3))
        #expect(AgentRuntimeLimits.compactByteCount(cut) <= maxBytes)

        let budget = try #require(fields["old_string"]?.stringValue).utf8.count
        #expect(budget > 0 && budget < 50)
        #expect(fields["new_string"]?.stringValue?.utf8.count == budget)
        #expect(fields["notes"]?.stringValue == nil)
        guard case .array(let notes) = fields["notes"] else {
            Issue.record("notes is not an array")
            return
        }
        #expect(notes[0].stringValue?.utf8.count == budget)
        #expect(notes[1] == .null)

        // One more byte each would not fit.
        func longer(_ key: String, _ count: Int) -> AgentRuntimeJSON {
            .string(String(original[key]?.stringValue?.prefix(count) ?? ""))
        }
        var bigger = fields
        bigger["old_string"] = longer("old_string", budget + 1)
        bigger["new_string"] = longer("new_string", budget + 1)
        bigger["notes"] = .array([.string(String(repeating: "c", count: budget + 1)), .null])
        #expect(AgentRuntimeLimits.compactByteCount(.object(bigger)) > maxBytes)
    }

    @Test func cutsEndOnACodePointBoundary() throws {
        // "é" is 2 bytes and "🐦" is 4: an odd budget must not split one.
        let input = AgentRuntimeJSON.object(["text": .string(String(repeating: "é🐦", count: 20))])
        for maxBytes in 20...40 {
            let cut = try #require(AgentRuntimeLimits.cappedToolInput(input, maxBytes: maxBytes).input)
            let text = try #require(cut["text"]?.stringValue)
            #expect(String(repeating: "é🐦", count: 20).hasPrefix(text))
            #expect(AgentRuntimeLimits.compactByteCount(cut) <= maxBytes)
        }
        let output = AgentRuntimeLimits.cappedOutputText(String(repeating: "é", count: 10), maxBytes: 7)
        #expect(output == ("ééé", true))
    }

    /// Each `result` shape a producer emits validates, and a shape it never
    /// emits doesn't (CROW-1628).
    @Test func toolResultShapesMatchTheSchema() throws {
        let validator = try Self.validator()
        let hunk = AgentRuntimeJSON.object([
            "old_start": .number(1), "old_lines": .number(1), "new_start": .number(1), "new_lines": .number(2),
            "lines": .array([.string("-a"), .string("+b"), .string("+c")]),
        ])
        let good: [AgentRuntimeJSON] = [
            .object(["type": .string("command"), "stdout": .string("ok\n"), "stderr": .string(""), "interrupted": .bool(false)]),
            // Codex: the exit code, beside the streams of one cut short, or
            // alone when they would only repeat the output (crow#1873).
            .object(["type": .string("command"), "stdout": .string("…"), "stderr": .string(""), "interrupted": .bool(true),
                     "exit_code": .number(130)]),
            .object(["type": .string("command"), "exit_code": .number(1)]),
            .object(["type": .string("file_change"), "change": .string("update"), "file_path": .string("/w/a"), "hunks": .array([hunk])]),
            .object(["type": .string("file_change"), "change": .string("create"), "file_path": .string("/w/b"), "hunks": .array([])]),
            .object(["type": .string("file_change"), "change": .string("update"), "file_path": .string("/w/a"),
                     "hunks": .array([hunk]), "staged": .bool(true)]),
            .object(["type": .string("file_change"), "change": .string("update"), "file_path": .string("/w/a"),
                     "hunks": .array([]), "diff_unavailable": .bool(true)]),
            .object(["type": .string("notebook_edit"), "file_path": .string("/w/n.ipynb"), "new_source": .string("x = 2"),
                     "old_source": .string("x = 1"), "edit_mode": .string("replace")]),
            .object(["type": .string("web_search"), "query": .string("crow"),
                     "links": .array([.object(["title": .string("Crow"), "url": .string("https://example.com")])])]),
        ]
        for value in good {
            #expect(validator.errors(value, against: "tool_result").isEmpty, "\(value)")
        }
        let bad: [AgentRuntimeJSON] = [
            .object(["type": .string("command"), "stdout": .string("ok")]),
            .object(["type": .string("command"), "stdout": .string("ok"), "exit_code": .number(0)]),
            .object(["type": .string("command"), "exit_code": .number(1.5)]),
            .object(["type": .string("command")]),
            .object(["type": .string("file_change"), "change": .string("delete"), "file_path": .string("/w/a"), "hunks": .array([])]),
            .object(["type": .string("file_change"), "change": .string("update"), "file_path": .string("/w/a"),
                     "hunks": .array([]), "originalFile": .string("whole file")]),
            // The flags are only ever set, never false.
            .object(["type": .string("file_change"), "change": .string("update"), "file_path": .string("/w/a"),
                     "hunks": .array([]), "staged": .bool(false)]),
            .object(["type": .string("image"), "data": .string("x")]),
        ]
        for value in bad {
            #expect(!validator.errors(value, against: "tool_result").isEmpty, "\(value)")
        }
    }

    /// `result` is cut by the `input` rule, to its own cap.
    @Test func aCutResultKeepsItsShape() throws {
        let stdout = String(repeating: "line\n", count: 100)
        let result = AgentRuntimeJSON.object([
            "type": .string("command"), "stdout": .string(stdout), "stderr": .string("e"), "interrupted": .bool(false),
        ])
        #expect(AgentRuntimeLimits.cappedToolResult(result) == (result, false))
        let cut = AgentRuntimeLimits.cappedToolResult(result, maxBytes: 120)
        #expect(cut.truncated)
        let kept = try #require(cut.result)
        #expect(kept["type"] == .string("command"))
        #expect(kept["stderr"] == .string("e"))
        #expect(stdout.hasPrefix(try #require(kept["stdout"]?.stringValue)))
        #expect(AgentRuntimeLimits.compactByteCount(kept) <= 120)
        #expect(AgentRuntimeLimits.maxToolResultBytes == 262_144)
        #expect(AgentRuntimeLimits.maxToolItemBytes == 917_504)
        #expect(AgentRuntimeLimits.maxToolProgressCharacters == 1_000)

        // However tight the cut, the fields that name the result stay whole.
        let path = "/w/Sources/Crow/AVeryLongFileName.swift"
        let change = AgentRuntimeJSON.object([
            "type": .string("file_change"), "change": .string("update"), "file_path": .string(path),
            "hunks": .array([.object([
                "old_start": .number(1), "old_lines": .number(0), "new_start": .number(1), "new_lines": .number(40),
                "lines": .array((0..<40).map { .string("+line \($0) of the new text") }),
            ])]),
        ])
        let tight = try #require(AgentRuntimeLimits.cappedToolResult(change, maxBytes: 700).result)
        #expect(tight["type"] == .string("file_change"))
        #expect(tight["change"] == .string("update"))
        #expect(tight["file_path"] == .string(path))
        #expect(AgentRuntimeLimits.compactByteCount(tight) <= 700)
        let validator = try Self.validator()
        #expect(validator.errors(tight, against: "tool_result").isEmpty)
        let links = AgentRuntimeJSON.object([
            "type": .string("web_search"), "query": .string("crow"),
            "links": .array([.object(["title": .string(String(repeating: "t", count: 400)), "url": .string("https://example.com/a/b")])]),
        ])
        let cutLinks = try #require(AgentRuntimeLimits.cappedToolResult(links, maxBytes: 120).result)
        guard case .array(let kept)? = cutLinks["links"] else { Issue.record("links aren't a list"); return }
        #expect(kept.first?["url"] == .string("https://example.com/a/b"))
        // Not even the whole fields fit: left out.
        #expect(AgentRuntimeLimits.cappedToolResult(change, maxBytes: 40).result == nil)
    }

    @Test func anInputWhoseStructureCannotFitIsLeftOut() {
        let input = AgentRuntimeJSON.object(["a": .number(1), "b": .array([.bool(true), .bool(false)])])
        let result = AgentRuntimeLimits.cappedToolInput(input, maxBytes: 10)
        #expect(result.input == nil)
        #expect(result.truncated)
    }

    @Test func outputTextKeepsItsStart() {
        #expect(AgentRuntimeLimits.cappedOutputText("short", maxBytes: 10) == ("short", false))
        #expect(AgentRuntimeLimits.cappedOutputText("0123456789abc", maxBytes: 10) == ("0123456789", true))
    }

    /// Sizes are counted the way `JSON.stringify` writes them, which for
    /// these values is also what JSONEncoder writes without escaping slashes.
    @Test func compactByteCountMatchesTheEncoder() throws {
        let value = AgentRuntimeJSON.object([
            "path": .string("/w/a b/é.swift"),
            "text": .string("quote \" backslash \\ newline \n tab \t bell \u{07} 🐦"),
            "list": .array([.bool(true), .null, .string("")]),
            "empty": .object([:]),
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        #expect(AgentRuntimeLimits.compactByteCount(value) == (try encoder.encode(value)).count)
        #expect(AgentRuntimeLimits.compactByteCount(.number(3)) == 1)
        #expect(AgentRuntimeLimits.compactByteCount(.number(-12)) == 3)
        #expect(AgentRuntimeLimits.compactByteCount(.number(1.5)) == 3)
    }

    /// `truncated-tool.json` was cut with test caps of 512 bytes for input
    /// and 256 for output. Cutting the originals here must give the same
    /// values, so the fixture pins the rule, not just a shape.
    @Test func theTruncatedFixtureIsWhatTheRuleProduces() throws {
        let cwd = "/Users/operator/Dev/Crow/crow-1613-adr-runtime-contract"
        let writeInput = AgentRuntimeJSON.object([
            "file_path": .string("\(cwd)/Packages/CrowCore/Sources/CrowCore/Generated.swift"),
            "content": .string(String(repeating: "let value = \"crow\"\n", count: 64)),
        ])
        let catOutput = (1...60).map { "ok \($0) - case \($0)\n" }.joined()

        var writes: [AgentRuntimeItem] = []
        var cats: [AgentRuntimeItem] = []
        for event in try Self.events("truncated-tool") {
            guard case .itemUpserted(let item) = event.body else { continue }
            if item.toolName == "Write" { writes.append(item) }
            if item.toolName == "Bash", item.status == .completed { cats.append(item) }
        }
        #expect(!writes.isEmpty && !cats.isEmpty)

        let capped = AgentRuntimeLimits.cappedToolInput(writeInput, maxBytes: 512)
        for write in writes {
            #expect(write.input == capped.input)
            #expect(write.inputTruncated == true)
        }
        let cappedOutput = AgentRuntimeLimits.cappedOutputText(catOutput, maxBytes: 256)
        for cat in cats {
            #expect(cat.outputText == cappedOutput.text)
            #expect(cat.outputTruncated == true)
        }
    }
}
