import Foundation
import Testing
@testable import CrowCore

/// The projection reducer (CROW-1619): #1613's golden scenarios replayed
/// through `AgentProjection.apply`, and the status-row rules, with no
/// database.
@Suite struct AgentProjectionTests {
    static let session = UUID(uuidString: "5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21")!

    static func events(_ name: String) throws -> [AgentRuntimeEvent] {
        try AgentRuntimeContractTests.events(name)
    }

    /// The state after the first `count` events of `name` (all by default).
    static func replay(_ name: String, first count: Int? = nil) throws -> AgentProjectionState {
        var state = AgentProjectionState(sessionID: session)
        let events = try events(name)
        AgentProjection.apply(Array(events.prefix(count ?? events.count)), to: &state)
        return state
    }

    // MARK: - Every scenario

    @Test(arguments: AgentRuntimeContractTests.scenarios)
    func everyScenarioProjectsEveryItemTurnAndRequest(_ name: String) throws {
        let events = try Self.events(name)
        let state = try Self.replay(name)

        // One sequence per event (a stored event keeps its own), and ordinals
        // dense from 1 in first-seen order.
        #expect(state.highWater == Self.expectedHighWater(events))
        #expect(state.orderedItems.map(\.ordinal) == (0..<state.items.count).map { Int64($0 + 1) })
        var firstSeen: [String] = []
        var lastSnapshot: [String: AgentRuntimeItem] = [:]
        var turns: Set<String> = []
        var lastRequest: [String: AgentRuntimeRequest] = [:]
        for event in events {
            switch event.body {
            case .itemUpserted(let item):
                if !firstSeen.contains(item.itemID) { firstSeen.append(item.itemID) }
                lastSnapshot[item.itemID] = item
            case .itemDelta(let delta):
                if !firstSeen.contains(delta.itemID) { firstSeen.append(delta.itemID) }
            case .turnStarted(let turn): turns.insert(turn.turnID)
            case .turnCompleted(let turn): turns.insert(turn.turnID)
            case .requestOpened(let request), .requestResolved(let request):
                lastRequest[request.requestID] = request
            default: break
            }
        }
        #expect(state.orderedItems.map(\.item.itemID) == firstSeen)
        // Every item ends as its latest snapshot (deltas only fill in between).
        for (id, snapshot) in lastSnapshot {
            #expect(state.items[id]?.item == snapshot, "item \(id)")
        }
        #expect(Set(state.turns.keys) == turns)
        #expect(state.turnCount == Int64(turns.count))
        #expect(state.requests.mapValues(\.request) == lastRequest)
        // Every scenario ends with no turn running and nothing open.
        #expect(state.status.activeTurnID == nil)
        #expect(state.status.pendingRequest == nil)
        #expect(state.status.runningSubagents == 0)
        #expect(state.status.doingNow == nil)
    }

    /// The rule: an event's `session_seq` if it has one, else one past the
    /// highest so far.
    static func expectedHighWater(_ events: [AgentRuntimeEvent]) -> Int64 {
        events.reduce(Int64(0)) { highWater, event in max(highWater, event.sessionSeq ?? highWater + 1) }
    }

    @Test func allScenariosInOneSessionKeepOneOrderAndCountEveryTurn() throws {
        var state = AgentProjectionState(sessionID: Self.session)
        var all: [AgentRuntimeEvent] = []
        for name in AgentRuntimeContractTests.scenarios {
            let events = try Self.events(name)
            all += events
            AgentProjection.apply(events, to: &state)
        }
        #expect(state.highWater == Self.expectedHighWater(all))
        #expect(state.orderedItems.map(\.ordinal) == (0..<state.items.count).map { Int64($0 + 1) })
        #expect(state.turnCount == Int64(state.turns.count))
        #expect(state.turns.values.allSatisfy { $0.status.isTerminal })
        // The last live scenario with a turn ran last: its turn is the
        // latest. Imported turns, applied after it, never are.
        #expect(state.status.runStatus == .completed)
        #expect(state.latestTurnID.map { state.turns[$0]?.imported } == .some(nil))
    }

    // MARK: - Scenarios

    @Test func textOnlyTurn() throws {
        let state = try Self.replay("text-only-turn")
        let items = state.orderedItems
        #expect(items.map(\.item.kind) == [.userMessage, .assistantMessage])
        #expect(items[1].item.text?.hasPrefix("ADR 0001 makes tmux the only terminal backend.") == true)
        #expect(items[1].createdSessionSeq == 4)  // the first delta started it
        #expect(items[1].updatedSessionSeq == 7)  // the snapshot replaced it
        #expect(items.allSatisfy { $0.threadID == AgentProjection.mainThreadID })

        let turn = try #require(state.turns["turn:claude:6b1f2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"])
        #expect(turn.status == .completed)
        #expect(turn.ordinal == 1)
        #expect(turn.startedAt == "2026-12-08T19:20:00.750Z")
        #expect(turn.endedAt == "2026-12-08T19:20:01.780Z")
        #expect(turn.durationMs == 2140)
        #expect(turn.costUSD == 0.0312)
        #expect(turn.usage?.totalInputTokens != nil)
        #expect(turn.context == AgentRuntimeContextUsage(usedTokens: 18234, windowTokens: 200000))
        #expect(turn.userItemID == items[0].item.itemID)

        #expect(state.status == AgentSessionStatus(
            sessionID: Self.session, runStatus: .completed,
            activityStartedAt: "2026-12-08T19:20:00.250Z",
            latestTurnCompletedAt: "2026-12-08T19:20:01.780Z",
            harness: .claude, capabilities: .claude))
    }

    @Test func streamingTextReadsWritingUntilItsSnapshot() throws {
        let state = try Self.replay("text-only-turn", first: 5)
        let message = try #require(state.items["item:claude:msg_01TextOnlyA1#0"])
        #expect(message.item.kind == .assistantMessage)
        #expect(message.item.status == .running)
        #expect(message.item.text == "ADR 0001 makes tmux the only terminal backend.")
        #expect(message.item.startedAt == "2026-12-08T19:20:00.830Z")
        #expect(state.status.runStatus == .running)
        #expect(state.status.activeTurnID == "turn:claude:6b1f2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d")
        #expect(state.status.doingNow == "Writing")
    }

    @Test func thinkingThenBashThenASteer() throws {
        #expect(try Self.replay("thinking-and-bash", first: 4).status.doingNow == "Thinking")
        let running = try Self.replay("thinking-and-bash", first: 10)
        // The steered message waits as `pending`; the command is still what runs.
        #expect(running.items["item:claude:0a1b2c3d-1111-4a6b-8c7d-0000000000a2"]?.item.status == .pending)
        #expect(running.status.doingNow == "Running swift")

        let state = try Self.replay("thinking-and-bash")
        #expect(state.orderedItems.map(\.item.kind) == [
            .userMessage, .reasoning, .assistantMessage, .toolCall, .userMessage, .assistantMessage,
        ])
        #expect(state.items["item:claude:msg_01ThinkBash1#0"]?.item.kind == .reasoning)
        #expect(state.items["item:claude:msg_01ThinkBash1#1"]?.item.kind == .assistantMessage)
        #expect(state.status.runStatus == .completed)
    }

    @Test func editNamesTheFileOnly() throws {
        let state = try Self.replay("edit-tool", first: 4)
        #expect(state.status.doingNow == "Editing AppConfig.swift")
    }

    @Test func todoListDrivesDoingNowBetweenTools() throws {
        #expect(try Self.replay("todo-list", first: 4).status.doingNow == "Updating the task list")
        #expect(try Self.replay("todo-list", first: 6).status.doingNow == "Adding the contract types")
        #expect(try Self.replay("todo-list", first: 9).status.doingNow == "Adding the fixtures")
        let state = try Self.replay("todo-list")
        let list = try #require(state.items["item:claude:toolu_01TodoFirst1#todo_list"])
        #expect(list.item.kind == .todoList)
        #expect(list.item.todos?.map(\.status) == [.completed, .inProgress, .pending])
        #expect(list.createdSessionSeq == 6)
        #expect(list.updatedSessionSeq == 9)
    }

    /// A task list stays `running` after its turn ends, and a subagent's after
    /// the subagent ends. Neither says what the session is doing now, and a
    /// store doesn't load either, so "doing now" reads only the active turn's
    /// main-thread list.
    @Test func aTaskListOfAnEndedTurnOrOfASubagentIsNotDoingNow() throws {
        var state = try Self.replay("todo-list")
        let earlier = try #require(state.items["item:claude:toolu_01TodoFirst1#todo_list"])
        #expect(earlier.item.status == .running)
        AgentProjection.apply([
            Self.event(.itemUpserted(AgentRuntimeItem(
                itemID: "item:user2", turnID: "turn:2", kind: .userMessage, status: .completed, text: "Thanks"))),
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:2", status: .running, userItemID: "item:user2"))),
            Self.event(.itemUpserted(AgentRuntimeItem(
                itemID: "item:think2", turnID: "turn:2", kind: .reasoning, status: .completed, text: "Done"))),
        ], to: &state)
        #expect(state.status.doingNow == "Working")

        func todoList(_ id: String, parent: String?, _ activeForm: String) -> AgentRuntimeEventBody {
            .itemUpserted(AgentRuntimeItem(
                itemID: id, turnID: "turn:s", parentItemID: parent, kind: .todoList, status: .running,
                todos: [AgentRuntimeTodo(content: activeForm, status: .inProgress, activeForm: activeForm)]))
        }
        func task(_ status: AgentItemStatus) -> AgentRuntimeEventBody {
            .itemUpserted(AgentRuntimeItem(
                itemID: "item:task", turnID: "turn:s", kind: .toolCall, status: status,
                toolName: "Task", toolKind: .task))
        }
        var sub = AgentProjectionState(sessionID: Self.session)
        AgentProjection.apply([
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:s", status: .running))),
            Self.event(task(.running)),
            Self.event(todoList("item:child#todo_list", parent: "item:task", "Checking the store")),
        ], to: &sub)
        #expect(sub.status.doingNow == "Running 1 subagent")
        AgentProjection.apply([Self.event(task(.completed))], to: &sub)
        #expect(sub.status.doingNow == "Working")
        AgentProjection.apply([Self.event(todoList("item:main#todo_list", parent: nil, "Writing the summary"))], to: &sub)
        #expect(sub.status.doingNow == "Writing the summary")
    }

    @Test func subagentCountsWhileItsTaskRuns() throws {
        let launched = try Self.replay("subagent", first: 6)
        #expect(launched.status.runningSubagents == 1)
        #expect(launched.status.doingNow == "Running 1 subagent")
        let child = try #require(launched.items["item:claude:toolu_01ChildGrep1"])
        #expect(child.threadID == "item:claude:toolu_01TaskLaunch1")
        #expect(child.item.parentItemID == "item:claude:toolu_01TaskLaunch1")

        let childText = try Self.replay("subagent", first: 9).items["item:claude:msg_01ChildText1#0"]
        #expect(childText?.threadID == "item:claude:toolu_01TaskLaunch1")
        #expect(childText?.item.text == "Two files read it: AppState.swift defines it, EngineHookRPCHandlers.swift applies transitions.")

        let done = try Self.replay("subagent", first: 12)
        #expect(done.status.runningSubagents == 0)
        #expect(done.status.doingNow == "Working")
        #expect(try Self.replay("subagent").status.runningSubagents == 0)
    }

    @Test func approvalWaitsThenRuns() throws {
        let turnID = "turn:claude:0a1b2c3d-5555-4a6b-8c7d-000000000006"
        let waiting = try Self.replay("approval-always-allow", first: 5)
        #expect(waiting.status.runStatus == .waiting)
        #expect(waiting.turns[turnID]?.status == .waiting)
        #expect(waiting.status.pendingRequest == AgentPendingRequestSummary(
            requestID: "request:claude:toolu_01ApproveGit1", kind: .command, toolName: "Bash",
            createdAt: "2026-12-08T19:25:01.000Z", responseCapability: .live(supportsFeedback: true)))
        #expect(waiting.status.doingNow == "Waiting for approval: Bash")
        #expect(waiting.status.activityStartedAt == "2026-12-08T19:25:00.250Z")

        let resolved = try Self.replay("approval-always-allow", first: 6)
        #expect(resolved.status.runStatus == .running)
        #expect(resolved.turns[turnID]?.status == .running)
        #expect(resolved.status.pendingRequest == nil)
        #expect(resolved.requests["request:claude:toolu_01ApproveGit1"]?.request.decision == .acceptForSession)
        #expect(resolved.requests["request:claude:toolu_01ApproveGit1"]?.createdSessionSeq == 5)
        #expect(resolved.requests["request:claude:toolu_01ApproveGit1"]?.updatedSessionSeq == 6)

        #expect(try Self.replay("approval-always-allow", first: 8).status.doingNow == "Working")
        #expect(try Self.replay("approval-always-allow").status.runStatus == .completed)
    }

    @Test func questionAfterRestartStaysOpenUntilAnsweredByMessage() throws {
        let asked = try Self.replay("question-after-restart", first: 5)
        #expect(asked.status.runStatus == .waiting)
        #expect(asked.status.pendingRequest?.kind == .userInput)
        #expect(asked.status.doingNow == "Waiting for your answer")

        // crowd closed the cut turn as failed and re-opened the question as
        // answerable by message.
        let reopened = try Self.replay("question-after-restart", first: 9)
        #expect(reopened.status.activeTurnID == nil)
        #expect(reopened.status.runStatus == .failed)
        #expect(reopened.status.lastErrorClass == .transportError)
        #expect(reopened.status.lastError == "The runner exited during the turn.")
        #expect(reopened.status.pendingRequest?.responseCapability == .message)
        #expect(reopened.status.doingNow == "Waiting for your answer")
        #expect(reopened.turns["turn:claude:0a1b2c3d-6666-4a6b-8c7d-000000000007"]?.failure?.failureClass == .transportError)

        let answered = try Self.replay("question-after-restart", first: 12)
        #expect(answered.status.pendingRequest == nil)

        let state = try Self.replay("question-after-restart")
        #expect(state.status.runStatus == .completed)
        #expect(state.status.lastErrorClass == nil)
        #expect(state.status.lastError == nil)
        #expect(state.status.activityStartedAt == "2026-12-08T19:26:36.500Z")
        #expect(state.turnCount == 2)
        #expect(state.latestTurnID == "turn:claude:0a1b2c3d-7777-4a6b-8c7d-000000000008")
    }

    @Test func interruptedTurnKeepsNoError() throws {
        #expect(try Self.replay("interrupted-turn", first: 4).status.doingNow == "Running make")
        let state = try Self.replay("interrupted-turn")
        #expect(state.status.runStatus == .interrupted)
        #expect(state.status.lastErrorClass == nil)
        #expect(state.status.latestTurnCompletedAt == "2026-12-08T19:27:13.500Z")
        #expect(state.items["item:claude:toolu_01Interrupt1"]?.item.status == .interrupted)
    }

    @Test func usageLimitFailureRecordsTheResetTime() throws {
        let state = try Self.replay("usage-limit-failure")
        #expect(state.status.runStatus == .failed)
        #expect(state.status.lastErrorClass == .usageLimit)
        #expect(state.status.lastError == "Claude usage limit reached. Your limit resets at 21:00 UTC.")
        #expect(state.status.lastErrorResetAt == "2026-12-08T21:00:00.000Z")
        let turn = try #require(state.turns["turn:claude:0a1b2c3d-9999-4a6b-8c7d-000000000010"])
        #expect(turn.failure?.code == "rate_limit_error")
    }

    @Test func imagesAndTruncationFlagsAreKept() throws {
        let images = try Self.replay("image-message").items["item:claude:0a1b2c3d-aaaa-4a6b-8c7d-000000000011"]
        #expect(images?.item.images?.first?.mediaType == "image/png")
        let cut = try Self.replay("truncated-tool")
        #expect(cut.items["item:claude:toolu_01CapWrite1"]?.item.inputTruncated == true)
        #expect(cut.items["item:claude:toolu_01CapCat1"]?.item.outputTruncated == true)
    }

    /// Earlier turns read back from a transcript (CROW-1686) are history.
    /// At no event does the session read working, and the status row stays
    /// as it was before the switch: no run status, no completion, no error.
    /// The derived status reads idle with nothing to flag until a live turn
    /// ends.
    @Test func importedTurnsLeaveTheStatusRowAsItWas() throws {
        let fresh = AgentSessionStatus(sessionID: Self.session)
        let events = try Self.events("imported-history")
        for count in 1...events.count {
            let state = try Self.replay("imported-history", first: count)
            #expect(state.status == fresh, "after event \(count)")
        }
        var state = try Self.replay("imported-history")
        #expect(state.turns.count == 2)
        #expect(state.turnCount == 2)
        #expect(state.latestTurnID == nil)
        #expect(state.turns.values.allSatisfy { $0.imported == true && $0.status == .completed })
        let second = try #require(state.turns["turn:claude:0f1e2d3c-0009-4a5b-8c6d-7e8f9a0b1c2d"])
        #expect(second.durationMs == 38100)
        #expect(second.startedAt == "2026-12-08T17:22:42.000Z")
        #expect(second.endedAt == "2026-12-08T17:23:20.000Z")
        #expect(second.ordinal == 2)

        // A turn that failed before the switch, at a usage limit, leaves no error either.
        let failed = "turn:claude:0f1e2d3c-0099-4a5b-8c6d-7e8f9a0b1c2d"
        AgentProjection.apply([
            AgentRuntimeEvent(sessionID: Self.session, runnerSeq: 17, at: "2026-12-08T17:30:00.000Z",
                              body: .turnStarted(AgentRuntimeTurnStarted(turnID: failed, status: .failed, imported: true))),
            AgentRuntimeEvent(sessionID: Self.session, runnerSeq: 18, at: "2026-12-08T17:30:05.000Z",
                              body: .turnCompleted(AgentRuntimeTurnCompleted(
                                turnID: failed, status: .failed,
                                failure: AgentRuntimeFailure(
                                    failureClass: .usageLimit, message: "Claude usage limit reached.",
                                    resetAt: "2099-01-01T00:00:00.000Z"),
                                usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1),
                                durationMs: 5000, imported: true))),
        ], to: &state)
        #expect(state.status == fresh)
        #expect(state.turns[failed]?.failure?.failureClass == .usageLimit)

        let now = try #require(RuntimeSessionStatus.parseTimestamp("2026-12-10T12:00:00.000Z"))
        let derived = RuntimeSessionStatus.derive(.init(runner: .live, status: state.status), now: now)
        #expect(derived.activity == .idle)
        #expect(derived.agentState == .idle)
        #expect(derived.lastErrorClass == nil)
        #expect(derived.latestRunStatus == nil)
        #expect(!derived.unseenCompletion(since: .distantPast))

        // The first live turn after them is the one the status row follows.
        AgentProjection.apply(try Self.events("text-only-turn"), to: &state)
        #expect(state.latestTurnID == "turn:claude:6b1f2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d")
        #expect(state.status.runStatus == .completed)
        #expect(state.status.latestTurnCompletedAt == "2026-12-08T19:20:01.780Z")
        #expect(state.turnCount == 4)
        // A live turn's row carries no flag.
        #expect(state.turns["turn:claude:6b1f2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"]?.imported == nil)
    }

    /// The suggested next message (crow#1734): the status row keeps the
    /// latest, until a turn starts or a runner starts the conversation again.
    @Test func theStatusRowKeepsTheLatestSuggestionUntilTheNextTurn() throws {
        let first = AgentRuntimeSuggestion(
            text: "Show me where the tmux window gets its name",
            turnID: "turn:claude:5a6b7c8d-1734-4a6b-8c7d-000000000001")
        #expect(try Self.replay("prompt-suggestion", first: 7).status.promptSuggestion == nil)
        let suggested = try Self.replay("prompt-suggestion", first: 8)
        #expect(suggested.status.promptSuggestion == first)
        #expect(suggested.status.runStatus == .completed)
        // The operator's message is recorded first; its turn makes it stale.
        #expect(try Self.replay("prompt-suggestion", first: 9).status.promptSuggestion == first)
        #expect(try Self.replay("prompt-suggestion", first: 10).status.promptSuggestion == nil)
        // The next turn's replaces it.
        var state = try Self.replay("prompt-suggestion")
        let second = AgentRuntimeSuggestion(
            text: "Add a test for a session name with spaces",
            turnID: "turn:claude:5a6b7c8d-1734-4a6b-8c7d-000000000002")
        #expect(state.status.promptSuggestion == second)

        // Setting or clearing it is a change to the status row.
        state.changes = AgentProjectionChanges()
        AgentProjection.apply(Self.event(.sessionStarted(AgentRuntimeSessionStarted(
            conversationID: "d4b2e8f1-1734-4c5a-9e0b-6a7c8d9e0f12", harness: .claude, capabilities: .claude))), to: &state)
        #expect(state.status.promptSuggestion == nil)
        #expect(state.changes.status)
        state.changes = AgentProjectionChanges()
        AgentProjection.apply(Self.event(.suggestionUpdated(second)), to: &state)
        #expect(state.status.promptSuggestion == second)
        #expect(state.changes.status)

        // An earlier turn read back from the transcript is older than it.
        AgentProjection.apply(Self.event(.turnStarted(AgentRuntimeTurnStarted(
            turnID: "turn:claude:old", status: .completed, imported: true))), to: &state)
        #expect(state.status.promptSuggestion == second)

        // One that comes while a turn runs is already stale.
        var running = AgentProjectionState(sessionID: Self.session)
        AgentProjection.apply([
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:claude:t", status: .running))),
            Self.event(.suggestionUpdated(first)),
        ], to: &running)
        #expect(running.status.promptSuggestion == nil)

        // The row stores it, and a row stored before it reads without one.
        let data = try JSONEncoder().encode(state.status)
        #expect(try JSONDecoder().decode(AgentSessionStatus.self, from: data) == state.status)
        let old = try JSONDecoder().decode(
            AgentSessionStatus.self, from: Data(#"{"session_id":"\#(Self.session.uuidString)","running_subagents":0}"#.utf8))
        #expect(old.promptSuggestion == nil)
    }

    /// crow#1868: the status row keeps the harness and capabilities of the
    /// latest `session.started`, so a snapshot carries them to a browser
    /// that joins after it.
    @Test func theStatusRowKeepsTheLatestHarnessAndCapabilities() throws {
        // Every scenario that starts a session ends with Claude's set.
        let state = try Self.replay("thinking-and-bash")
        #expect(state.status.harness == .claude)
        #expect(state.status.capabilities == .claude)
        // Before any session.started there is none.
        let imported = try Self.replay("imported-history")
        #expect(imported.status.harness == nil && imported.status.capabilities == nil)

        // A start that names another harness replaces both, as a change to the row.
        var next = state
        next.changes = AgentProjectionChanges()
        AgentProjection.apply(Self.event(.sessionStarted(AgentRuntimeSessionStarted(
            conversationID: "thr_01", harness: .codex, capabilities: .codex))), to: &next)
        #expect(next.status.harness == .codex)
        #expect(next.status.capabilities == .codex)
        #expect(next.changes.status)

        // The same start again changes nothing.
        next.changes = AgentProjectionChanges()
        AgentProjection.apply(Self.event(.sessionStarted(AgentRuntimeSessionStarted(
            conversationID: "thr_01", harness: .codex, capabilities: .codex))), to: &next)
        #expect(!next.changes.status)

        // Turns, items and requests leave them alone.
        AgentProjection.apply([
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:codex:t", status: .running))),
            Self.event(.turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "turn:codex:t", status: .completed,
                usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 1))),
        ], to: &next)
        #expect(next.status.harness == .codex && next.status.capabilities == .codex)

        // The row stores them.
        let data = try JSONEncoder().encode(next.status)
        #expect(try JSONDecoder().decode(AgentSessionStatus.self, from: data) == next.status)
    }

    @Test func unknownEventsChangeNothingButTheSequence() throws {
        let state = try Self.replay("unknown-event")
        #expect(state.highWater == 43)  // the fixture's events carry a store's sequences
        #expect(state.items.count == 1)
        #expect(state.turns.isEmpty)
        #expect(state.status.runStatus == nil)
    }

    // MARK: - Rules

    static func event(_ body: AgentRuntimeEventBody, at: String = "2026-12-08T20:00:00.000Z", session: UUID = session, v: Int = 1) -> AgentRuntimeEvent {
        AgentRuntimeEvent(v: v, sessionID: session, at: at, body: body)
    }

    static func request(
        _ id: String, kind: AgentRequestKind, createdAt: String, turn: String = "turn:t1",
        status: AgentRequestStatus = .pending
    ) -> AgentRuntimeEventBody {
        .requestOpened(AgentRuntimeRequest(
            requestID: id, turnID: turn, kind: kind, status: status,
            responseCapability: .live(supportsFeedback: nil), createdAt: createdAt, toolName: "Tool-\(id)"))
    }

    @Test func approvalsComeBeforeQuestionsAndNewerBeforeOlder() {
        var state = AgentProjectionState(sessionID: Self.session)
        AgentProjection.apply([
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:t1", status: .running))),
            Self.event(Self.request("q-new", kind: .userInput, createdAt: "2026-12-08T20:00:09.000Z")),
            Self.event(Self.request("a-old", kind: .command, createdAt: "2026-12-08T20:00:01.000Z")),
            Self.event(Self.request("a-new", kind: .fileChange, createdAt: "2026-12-08T20:00:05.000Z")),
        ], to: &state)
        #expect(state.status.pendingRequest?.requestID == "a-new")
        #expect(state.pendingRequests.map(\.requestID) == ["a-new", "a-old", "q-new"])
        #expect(state.status.doingNow == "Waiting for approval: Tool-a-new")
    }

    @Test func aLateCompletionOfAnOlderTurnLeavesTheStatusAlone() {
        var state = AgentProjectionState(sessionID: Self.session)
        let usage = AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1)
        AgentProjection.apply([
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:old", status: .running))),
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:new", status: .running))),
            Self.event(.turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "turn:old", status: .failed,
                failure: AgentRuntimeFailure(failureClass: .providerError, message: "late"),
                usage: usage, durationMs: 1)), at: "2026-12-08T20:00:09.000Z"),
        ], to: &state)
        #expect(state.turns["turn:old"]?.status == .failed)
        #expect(state.status.activeTurnID == "turn:new")
        #expect(state.status.runStatus == .running)
        #expect(state.status.lastErrorClass == nil)
        #expect(state.status.latestTurnCompletedAt == nil)
    }

    @Test func eventsOfAnotherSessionOrANewerVersionAreSkipped() {
        var state = AgentProjectionState(sessionID: Self.session)
        AgentProjection.apply([
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:x", status: .running)), session: UUID()),
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:y", status: .running)),
                       v: AgentRuntimeProtocol.version + 1),
        ], to: &state)
        #expect(state.turns.isEmpty)
        #expect(state.highWater == 0)
        #expect(state.changes.isEmpty)
    }

    @Test func storedSequencesAreUsedAndChangesTracked() {
        var state = AgentProjectionState(sessionID: Self.session, highWater: 40)
        var event = Self.event(.itemDelta(AgentRuntimeItemDelta(
            itemID: "item:a", turnID: "turn:t", stream: .thinking, text: "hm")))
        event.sessionSeq = 41
        AgentProjection.apply(event, to: &state)
        #expect(state.highWater == 41)
        #expect(state.items["item:a"]?.createdSessionSeq == 41)
        #expect(state.items["item:a"]?.item.kind == .reasoning)
        #expect(state.changes.itemIDs == ["item:a"])
        #expect(state.changes.status)
        // An unknown stream starts nothing.
        AgentProjection.apply(Self.event(.itemDelta(AgentRuntimeItemDelta(
            itemID: "item:b", turnID: "turn:t", stream: .unknown("audio"), text: "x"))), to: &state)
        #expect(state.items["item:b"] == nil)
    }

    @Test func rowsToLoadNameEveryRowTheEventsTouch() {
        let status = AgentSessionStatus(sessionID: Self.session, activeTurnID: "turn:active")
        let rows = AgentProjection.rowsToLoad(for: [
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:t", status: .running, userItemID: "item:user"))),
            Self.event(.itemDelta(AgentRuntimeItemDelta(itemID: "item:d", turnID: "turn:d", stream: .text, text: "x"))),
            Self.event(Self.request("r", kind: .command, createdAt: "x", turn: "turn:r")),
            Self.event(.taskUpdated(Self.task("k1", startedAt: "2026-12-08T20:00:00.000Z"))),
        ], status: status, latestTurnID: "turn:latest")
        #expect(rows.itemIDs == ["item:user", "item:d", "item:claude:toolu_k1"])
        #expect(rows.turnIDs == ["turn:active", "turn:latest", "turn:t", "turn:d", "turn:r"])
        #expect(rows.requestIDs == ["r"])
        #expect(rows.taskIDs == ["k1"])
    }

    // MARK: - Tasks (crow#1695)

    static func task(
        _ id: String, kind: AgentTaskKind = .shell, status: AgentTaskStatus = .running, startedAt: String,
        endedAt: String? = nil, summary: String? = nil, ambient: Bool? = nil
    ) -> AgentRuntimeTask {
        AgentRuntimeTask(
            taskID: id, kind: kind, status: status, description: "Task \(id)", itemID: "item:claude:toolu_\(id)",
            startedAt: startedAt, endedAt: endedAt, summary: summary, isBackgrounded: true, ambient: ambient)
    }

    @Test func backgroundTasksProjectApartFromTurns() throws {
        let state = try Self.replay("background-tasks")
        let tasks = state.tasks.mapValues(\.task)
        #expect(tasks.count == 4)
        #expect(tasks["bnteuyrlu"]?.kind == .shell)
        #expect(tasks["bqx595gla"]?.kind == .monitor)
        #expect(tasks["a7d6c3dd1a28e6929"]?.kind == .subagent)
        #expect(tasks["w0live"]?.ambient == true)
        #expect(tasks["bqx595gla"]?.status == .stopped)
        #expect(tasks["bnteuyrlu"]?.status == .completed)
        #expect(tasks["bnteuyrlu"]?.summary?.contains("exit code 0") == true)
        #expect(tasks["a7d6c3dd1a28e6929"]?.usage == AgentRuntimeTaskUsage(totalTokens: 38000, toolUses: 3, durationMs: 30100))
        #expect(state.liveTasks.isEmpty)
        // The background command's call ran until its task ended, then took its summary.
        let call = try #require(state.items["item:claude:toolu_01BgParity1"]?.item)
        #expect(call.status == .completed)
        #expect(call.outputText == tasks["bnteuyrlu"]?.summary)
        // The turns Claude started to read a notification say so; the operator's says nothing.
        let causes = state.turns.values.sorted { $0.ordinal < $1.ordinal }.map { $0.cause?.taskID }
        #expect(causes == [nil, "a7d6c3dd1a28e6929", "bnteuyrlu"])
        // The result's word, on turn.completed, wins over the guess made when the turn started.
        var confirmed = AgentProjectionState(sessionID: Self.session)
        AgentProjection.apply([
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:w", status: .running))),
            Self.event(.turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "turn:w", status: .completed, usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1),
                durationMs: 1, cause: AgentRuntimeTurnCause(kind: .taskNotification)))),
        ], to: &confirmed)
        #expect(confirmed.turns["turn:w"]?.cause == AgentRuntimeTurnCause(kind: .taskNotification))
        // A result that names something else replaces an inferred wake; one
        // that names nothing (no origin) leaves it.
        let usage = AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1)
        let inferred = AgentRuntimeTurnCause(kind: .taskNotification, taskID: "b1")
        var corrected = AgentProjectionState(sessionID: Self.session)
        AgentProjection.apply([
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:x", status: .running, cause: inferred))),
            Self.event(.turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "turn:x", status: .completed, usage: usage, durationMs: 1,
                cause: AgentRuntimeTurnCause(kind: .other)))),
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:y", status: .running, cause: inferred))),
            Self.event(.turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "turn:y", status: .completed, usage: usage, durationMs: 1))),
        ], to: &corrected)
        #expect(corrected.turns["turn:x"]?.cause == AgentRuntimeTurnCause(kind: .other))
        #expect(corrected.turns["turn:y"]?.cause == inferred)

        // Midway, after the launching turn closed: three running, one ambient, none in a turn.
        let midway = try Self.replay("background-tasks", first: 16)
        #expect(midway.turns.values.allSatisfy { $0.status != .running })
        #expect(midway.liveTasks.map(\.taskID) == ["bnteuyrlu", "bqx595gla", "a7d6c3dd1a28e6929", "w0live"])
        #expect(midway.liveTasks.filter(\.isActivity).count == 3)
        #expect(midway.items["item:claude:toolu_01BgParity1"]?.item.status == .running)
    }

    @Test func aTaskKeepsItsLatestSnapshotAndEndsWithItsRunner() {
        var state = AgentProjectionState(sessionID: Self.session)
        var first = Self.event(.taskUpdated(Self.task("b", startedAt: "2026-12-08T20:00:02.000Z")))
        first.sessionSeq = 5
        AgentProjection.apply([
            first,
            Self.event(.taskUpdated(Self.task("a", kind: .subagent, startedAt: "2026-12-08T20:00:01.000Z"))),
            Self.event(.taskUpdated(Self.task("w", kind: .monitor, startedAt: "2026-12-08T20:00:00.000Z", ambient: true))),
        ], to: &state)
        #expect(state.changes.taskIDs == ["a", "b", "w"])
        #expect(state.liveTasks.map(\.taskID) == ["w", "a", "b"])
        #expect(state.tasks["b"]?.createdSessionSeq == 5)

        AgentProjection.apply(Self.event(.taskUpdated(Self.task(
            "b", status: .completed, startedAt: "2026-12-08T20:00:02.000Z",
            endedAt: "2026-12-08T20:00:09.000Z", summary: "done"))), to: &state)
        #expect(state.tasks["b"]?.task.summary == "done")
        #expect(state.tasks["b"]?.createdSessionSeq == 5)
        #expect(state.tasks["b"]?.updatedSessionSeq == state.highWater)
        #expect(state.liveTasks.map(\.taskID) == ["w", "a"])

        // The calls that launched them: a's and w's run on past their turn, b's took its end.
        func call(_ id: String, _ status: AgentItemStatus, completedAt: String? = nil) -> AgentRuntimeEvent {
            Self.event(.itemUpserted(AgentRuntimeItem(
                itemID: "item:claude:toolu_\(id)", turnID: "turn:t1", kind: .toolCall, status: status,
                startedAt: "2026-12-08T20:00:00.000Z", completedAt: completedAt, toolName: "Bash", toolKind: .command)))
        }
        AgentProjection.apply([
            call("a", .running), call("w", .running), call("b", .completed, completedAt: "2026-12-08T20:00:09.000Z"),
        ], to: &state)
        state.changes = AgentProjectionChanges()

        // The runner died: what it ran died with it, and so did the calls still waiting on it.
        AgentProjection.apply(Self.event(
            .sessionEnded(AgentRuntimeSessionEnded(reason: .crashed, exitCode: 1)), at: "2026-12-08T20:01:00.000Z"), to: &state)
        #expect(state.liveTasks.isEmpty)
        #expect(state.tasks["a"]?.task.status == .interrupted)
        #expect(state.tasks["a"]?.task.endedAt == "2026-12-08T20:01:00.000Z")
        #expect(state.tasks["b"]?.task.status == .completed)
        #expect(state.tasks["b"]?.task.endedAt == "2026-12-08T20:00:09.000Z")
        for id in ["a", "w"] {
            let item = state.items["item:claude:toolu_\(id)"]?.item
            #expect(item?.status == .interrupted, "\(id)")
            #expect(item?.completedAt == "2026-12-08T20:01:00.000Z", "\(id)")
        }
        #expect(state.items["item:claude:toolu_b"]?.item.status == .completed)
        #expect(state.items["item:claude:toolu_b"]?.item.completedAt == "2026-12-08T20:00:09.000Z")
        #expect(state.changes.itemIDs == ["item:claude:toolu_a", "item:claude:toolu_w"])
    }

    // MARK: - Status with live tasks (crow#1696)

    @Test func theStatusRowFollowsLiveTasksAfterTheirTurnEnds() throws {
        let parity = "bnteuyrlu", monitor = "bqx595gla", survey = "a7d6c3dd1a28e6929"
        let parityLine = "1 background command: Run make parity gates in the background"

        // The launching turn closed with a command, a Monitor and a subagent
        // still running (and an ambient watch, which is never listed).
        let launched = try Self.replay("background-tasks", first: 15)
        #expect(launched.status.activeTurnID == nil)
        #expect(launched.status.runStatus == .completed)
        #expect(launched.status.backgroundTasks.map(\.taskID) == [parity, monitor, survey])
        #expect(launched.status.backgroundTasks.map(\.kind) == [.shell, .monitor, .subagent])
        #expect(launched.status.backgroundTasks.first?.description == "Run make parity gates in the background")
        #expect(launched.status.backgroundTasks.first?.startedAt == "2026-12-08T19:20:00.200Z")
        #expect(launched.status.runningSubagents == 1)
        #expect(launched.status.isWorkingInBackground)
        #expect(launched.status.doingNow == "Running 1 subagent and 1 background command")

        // The subagent ended: the command still keeps it working.
        let surveyed = try Self.replay("background-tasks", first: 18)
        #expect(surveyed.status.backgroundTasks.map(\.taskID) == [parity, monitor])
        #expect(surveyed.status.runningSubagents == 0)
        #expect(surveyed.status.doingNow == parityLine)

        // Its end woke the agent: the turn continues the working stretch the
        // operator's message began, rather than starting a new one.
        let woken = try Self.replay("background-tasks", first: 19)
        #expect(woken.status.activeTurnID != nil)
        #expect(woken.status.activityStartedAt == launched.status.activityStartedAt)
        #expect(woken.status.activityStartedAt == "2026-12-08T19:20:00.000Z")
        #expect(woken.status.doingNow == "Working")

        // The wake turn stopped the Monitor and ended; the command runs on.
        let stopped = try Self.replay("background-tasks", first: 27)
        #expect(stopped.status.activeTurnID == nil)
        #expect(stopped.status.backgroundTasks.map(\.taskID) == [parity])
        #expect(stopped.status.doingNow == parityLine)

        // The last one ended: the session reads as a turn ending does.
        let settled = try Self.replay("background-tasks", first: 28)
        #expect(settled.status.backgroundTasks.isEmpty)
        #expect(!settled.status.isWorkingInBackground)
        #expect(settled.status.doingNow == nil)

        // The next wake starts a stretch of its own.
        let last = try Self.replay("background-tasks", first: 30)
        #expect(last.status.activityStartedAt == "2026-12-08T19:21:32.400Z")
    }

    @Test func aMonitorAloneIsListedButKeepsNothingWorking() {
        var state = AgentProjectionState(sessionID: Self.session)
        AgentProjection.apply([
            Self.event(.taskUpdated(Self.task("m", kind: .monitor, startedAt: "2026-12-08T20:00:01.000Z"))),
            Self.event(.taskUpdated(Self.task("w", kind: .shell, startedAt: "2026-12-08T20:00:02.000Z", ambient: true))),
        ], to: &state)
        #expect(state.status.backgroundTasks.map(\.taskID) == ["m"])
        #expect(!state.status.isWorkingInBackground)
        #expect(state.status.doingNow == nil)
    }

    @Test func subagentsCountOnceByTaskOrByCallWhetherOrNotTheirTurnIsOpen() {
        var state = AgentProjectionState(sessionID: Self.session)
        func call(_ id: String, turn: String) -> AgentRuntimeEvent {
            Self.event(.itemUpserted(AgentRuntimeItem(
                itemID: "item:claude:toolu_\(id)", turnID: turn, kind: .toolCall, status: .running,
                toolName: "Agent", toolKind: .task)))
        }
        AgentProjection.apply([
            // An earlier turn left a background subagent running.
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:t0", status: .running))),
            call("old", turn: "turn:t0"),
            Self.event(.taskUpdated(Self.task("old", kind: .subagent, startedAt: "2026-12-08T20:00:00.000Z"))),
            Self.event(.turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "turn:t0", status: .completed, usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1),
                durationMs: 1))),
        ], to: &state)
        #expect(state.status.runningSubagents == 1)
        #expect(state.status.doingNow == "Running 1 subagent")

        // The next turn's own subagent counts by its call and its task, once.
        AgentProjection.apply([
            Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:t1", status: .running))),
            call("new", turn: "turn:t1"),
            Self.event(.taskUpdated(Self.task("new", kind: .subagent, startedAt: "2026-12-08T20:00:05.000Z"))),
            // An ambient one never counts.
            Self.event(.taskUpdated(Self.task("amb", kind: .subagent, startedAt: "2026-12-08T20:00:06.000Z", ambient: true))),
        ], to: &state)
        #expect(state.status.runningSubagents == 2)
        // The turn's line names the turn's own work.
        #expect(state.status.doingNow == "Running 1 subagent")

        // A runner older than the task events sends only the call.
        AgentProjection.apply(call("bare", turn: "turn:t1"), to: &state)
        #expect(state.status.runningSubagents == 3)
        #expect(state.status.doingNow == "Running 2 subagents")

        // The runner died: what it ran died with it.
        AgentProjection.apply(Self.event(.sessionEnded(AgentRuntimeSessionEnded(reason: .crashed))), to: &state)
        #expect(state.status.backgroundTasks.isEmpty)
        #expect(state.status.runningSubagents == 1)  // the bare call, until crowd closes its turn
    }

    @Test func theBackgroundLineNamesWhatKeepsTheSessionWorking() {
        func summary(_ kind: AgentTaskKind, _ description: String = "x") -> AgentBackgroundTaskSummary {
            AgentBackgroundTaskSummary(
                taskID: UUID().uuidString, kind: kind, description: description, startedAt: "2026-12-08T20:00:00.000Z")
        }
        #expect(AgentProjection.backgroundLine([]) == nil)
        #expect(AgentProjection.backgroundLine([summary(.monitor)]) == nil)
        #expect(AgentProjection.backgroundLine([summary(.subagent)]) == "Running 1 subagent")
        #expect(AgentProjection.backgroundLine([summary(.subagent), summary(.subagent)]) == "Running 2 subagents")
        #expect(AgentProjection.backgroundLine([summary(.shell, "make"), summary(.monitor)]) == "1 background command: make")
        #expect(AgentProjection.backgroundLine([summary(.shell, "  ")]) == "1 background command")
        #expect(AgentProjection.backgroundLine([summary(.shell), summary(.shell)]) == "2 background commands")
        #expect(AgentProjection.backgroundLine([summary(.workflow, "Review")]) == "1 background workflow: Review")
        #expect(AgentProjection.backgroundLine([summary(.shell), summary(.workflow)]) == "2 background tasks")
        #expect(AgentProjection.backgroundLine([summary(.unknown("teammate"), "Pair")]) == "1 background task: Pair")
        #expect(AgentProjection.backgroundLine([summary(.subagent), summary(.shell), summary(.shell), summary(.monitor)])
            == "Running 1 subagent and 2 background commands")
        #expect(AgentProjection.backgroundLine([summary(.subagent), summary(.subagent), summary(.other)])
            == "Running 2 subagents and 1 background task")
        let long = AgentProjection.backgroundLine([summary(.shell, String(repeating: "y", count: 1000))])
        #expect(long?.count == AgentProjection.maxDoingNowLength)
    }

    @Test func liveTasksKeepTheirParentInTheStatusRow() {
        var state = AgentProjectionState(sessionID: Self.session)
        var child = Self.task("c", kind: .shell, startedAt: "2026-12-08T20:00:02.000Z")
        child.parentTaskID = "p"
        AgentProjection.apply([
            Self.event(.taskUpdated(Self.task("p", kind: .subagent, startedAt: "2026-12-08T20:00:01.000Z"))),
            Self.event(.taskUpdated(child)),
        ], to: &state)
        #expect(state.status.backgroundTasks == [
            AgentBackgroundTaskSummary(taskID: "p", kind: .subagent, description: "Task p", startedAt: "2026-12-08T20:00:01.000Z"),
            AgentBackgroundTaskSummary(
                taskID: "c", kind: .shell, description: "Task c", startedAt: "2026-12-08T20:00:02.000Z", parentTaskID: "p"),
        ])
    }

    @Test func aTaskDecodesUnknownKindsAndStatusesAndOmitsWhatItLacks() throws {
        let json = #"{"task_id":"k","kind":"teammate","status":"paused","description":"d","started_at":"2026-12-08T20:00:00.000Z","is_backgrounded":false}"#
        let task = try JSONDecoder().decode(AgentRuntimeTask.self, from: Data(json.utf8))
        #expect(task.kind == .unknown("teammate"))
        #expect(task.status == .unknown("paused"))
        #expect(!task.status.isLive)
        #expect(!task.isActivity)
        let encoded = try #require(String(data: try JSONEncoder().encode(task), encoding: .utf8))
        for key in ["run_id", "item_id", "ended_at", "summary", "usage", "ambient"] {
            #expect(!encoded.contains(key))
        }
        let cause = try JSONDecoder().decode(AgentRuntimeTurnStarted.self, from: Data(
            #"{"turn_id":"turn:w","status":"running","cause":{"kind":"cron","task_id":"k"}}"#.utf8)).cause
        #expect(cause == AgentRuntimeTurnCause(kind: .unknown("cron"), taskID: "k"))
    }

    @Test(arguments: [
        ("swift test --package-path Packages/CrowCore", "swift"),
        ("cd Packages/CrowCore && FOO=1 /usr/bin/swift build", "swift"),
        ("sudo -n make install", "make"),
        ("env GH_TOKEN=secret gh pr view 12", "gh"),
        ("  npm  run test", "npm"),
        ("cd somewhere", nil),
    ] as [(String, String?)])
    func programNameNeverShowsArguments(_ command: String, _ expected: String?) {
        #expect(AgentProjection.programName(command) == expected)
    }

    @Test func doingNowNamesToolsWithoutTheirArguments() {
        func line(_ name: String, _ kind: AgentToolKind, _ input: AgentRuntimeJSON?) -> String? {
            var state = AgentProjectionState(sessionID: Self.session)
            AgentProjection.apply([
                Self.event(.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:t", status: .running))),
                Self.event(.itemUpserted(AgentRuntimeItem(
                    itemID: "item:tool", turnID: "turn:t", kind: .toolCall, status: .running,
                    toolName: name, toolKind: kind, input: input))),
            ], to: &state)
            return state.status.doingNow
        }
        #expect(line("Read", .fileRead, .object(["file_path": .string("/a/b/Notes.md")])) == "Reading Notes.md")
        #expect(line("NotebookEdit", .fileChange, .object(["notebook_path": .string("/x/n.ipynb")])) == "Editing n.ipynb")
        #expect(line("Grep", .search, nil) == "Searching")
        #expect(line("WebFetch", .web, .object(["url": .string("https://example.com/a?token=1")])) == "Fetching example.com")
        #expect(line("WebSearch", .web, nil) == "Searching the web")
        #expect(line("mcp__corveil__search", .mcp, nil) == "corveil: search")
        #expect(line("Frobnicate", .other, nil) == "Using Frobnicate")
        let long = String(repeating: "x", count: 300)
        #expect(line(long, .other, nil)?.count == AgentProjection.maxDoingNowLength)
    }
}
