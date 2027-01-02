import Foundation
import Testing
import CrowCore
import CrowIPC
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// crow#1623: one session-keyed input route. A terminal session keeps its
/// managed terminal through `TerminalRouter`; an SDK session gets the
/// runtime's send, respond and interrupt. No tmux and no runner: the pane and
/// the runtime are fakes.
@Suite("Agent input route (crow#1623)")
@MainActor
struct AgentInputRouterTests {
    final class Pane: @unchecked Sendable {
        var typed: [(UUID, String)] = []
        var canSend = true
    }

    struct Fixture {
        let appState: AppState
        let runtime: FakeAgentRuntime
        let requests: FakeRequestSource
        let pane: Pane
        let router: AgentInputRouter
        let sdk: Session
        let term: Session
        let managed: SessionTerminal
    }

    static func fixture() -> Fixture {
        let appState = AppState()
        var sdk = Session(name: "sdk-work", kind: .work, agentKind: .claudeCode)
        sdk.agentRuntime = .sdk
        let term = Session(name: "term-work", kind: .work, agentKind: .claudeCode)
        let managed = SessionTerminal(sessionID: term.id, name: "Claude Code", cwd: "/work", isManaged: true)
        appState.sessions = [sdk, term]
        appState.terminals[term.id] = [managed]
        let pane = Pane()
        let runtime = FakeAgentRuntime()
        let requests = FakeRequestSource()
        let router = AgentInputRouter(
            appState: appState, runtime: runtime, requests: requests,
            terminal: .init(
                canSend: { _ in pane.canSend },
                deliver: { terminal, text in pane.typed.append((terminal.id, text)) }))
        return Fixture(appState: appState, runtime: runtime, requests: requests, pane: pane, router: router,
                       sdk: sdk, term: term, managed: managed)
    }

    // MARK: - Route

    @Test("A terminal session routes to its managed terminal; an SDK session to its runtime")
    func routeByRuntime() {
        let f = Self.fixture()
        guard case .terminal(let terminal) = f.router.route(for: f.term.id) else {
            Issue.record("expected the managed terminal")
            return
        }
        #expect(terminal.id == f.managed.id)
        #expect(f.router.route(for: f.sdk.id).isRuntime)
        guard case .unavailable = f.router.route(for: UUID()) else {
            Issue.record("an unknown session has no route")
            return
        }
    }

    @Test("Without a supervisor an SDK session has no route, and never falls back to a terminal")
    func noSupervisor() {
        let f = Self.fixture()
        f.appState.terminals[f.sdk.id] = [
            SessionTerminal(sessionID: f.sdk.id, name: "Claude Code", cwd: "/work", isManaged: true),
        ]
        let router = AgentInputRouter(appState: f.appState, runtime: nil)
        guard case .unavailable(let why) = router.route(for: f.sdk.id) else {
            Issue.record("expected no route")
            return
        }
        #expect(why.contains("SDK runtime"))
    }

    @Test("canDeliver: the terminal's window, or an attached runner")
    func canDeliver() {
        let f = Self.fixture()
        #expect(f.router.canDeliver(sessionID: f.term.id))
        f.pane.canSend = false
        #expect(!f.router.canDeliver(sessionID: f.term.id))
        #expect(!f.router.canDeliver(sessionID: f.sdk.id), "no runner yet")
        f.runtime.attach(f.sdk.id)
        #expect(f.router.canDeliver(sessionID: f.sdk.id))
        f.runtime.detach(f.sdk.id)
        #expect(!f.router.canDeliver(sessionID: f.sdk.id), "reconnecting isn't attached")
    }

    // MARK: - Deliver

    @Test("A terminal session's text is typed into its managed terminal unchanged")
    func deliverToTerminal() async throws {
        let f = Self.fixture()
        let receipt = try await f.router.deliver(sessionID: f.term.id, text: "hi\n", mode: .queue, origin: .operatorSend)
        #expect(receipt == AgentInputReceipt(route: "terminal"))
        #expect(f.pane.typed.map(\.1) == ["hi\n"])
        #expect(f.pane.typed.first?.0 == f.managed.id)
        #expect(f.runtime.sent.isEmpty)
    }

    @Test("An SDK session gets one message: the trailing newline dropped, inner newlines kept, in the mode asked")
    func deliverToRuntime() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        let receipt = try await f.router.deliver(
            sessionID: f.sdk.id, text: "first\nsecond\n", mode: .steer, origin: .operatorSend)
        #expect(receipt.route == "sdk")
        #expect(receipt.mode == .steer)
        try await f.router.deliver(sessionID: f.sdk.id, text: "later\r\n", mode: .queue, origin: .autoRespond)
        #expect(f.runtime.sent.map(\.text) == ["first\nsecond", "later"])
        #expect(f.runtime.sent.map(\.mode) == [.steer, .queue])
        #expect(receipt.commandID == f.runtime.sent.first?.commandID)
        #expect(f.pane.typed.isEmpty, "no keystrokes")
    }

    @Test("deliver tells a runner's refusal from a send whose answer never came")
    func refusalIsTyped() async {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id)
        f.runtime.refuseNextSends(1)
        await #expect(throws: AgentInputError.runtimeRefused(
            "The SDK runtime didn't take the message: the sidecar is stopping")) {
            try await f.router.deliver(sessionID: f.sdk.id, text: "x", origin: .operatorSend)
        }
        f.runtime.loseNextAcks(1)
        await #expect(throws: AgentInputError.notDelivered(
            "The SDK runtime didn't take the message: The runner didn't answer in time.")) {
            try await f.router.deliver(sessionID: f.sdk.id, text: "y", origin: .operatorSend)
        }
    }

    @Test("A caller's command id names the SDK message; none mints one")
    func deliverWithCommandID() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id)
        let id = UUID()
        let receipt = try await f.router.deliver(
            sessionID: f.sdk.id, text: "x", mode: .queue, origin: .autoRespond, commandID: id)
        #expect(receipt.commandID == id)
        #expect(f.runtime.sent.last?.commandID == id)
        let minted = try await f.router.deliver(sessionID: f.sdk.id, text: "y", origin: .operatorSend)
        #expect(minted.commandID != nil && minted.commandID != id)
    }

    @Test("runtimeMessage keeps everything but one trailing newline, and refuses a blank message")
    func runtimeMessage() {
        #expect(AgentInputRouter.runtimeMessage("a\n") == "a")
        #expect(AgentInputRouter.runtimeMessage("a\n\n") == "a\n")
        #expect(AgentInputRouter.runtimeMessage("a\r\n") == "a")
        #expect(AgentInputRouter.runtimeMessage("  a b  ") == "  a b  ")
        #expect(AgentInputRouter.runtimeMessage("\n") == nil)
        #expect(AgentInputRouter.runtimeMessage("   ") == nil)
    }

    @Test("An SDK session refuses text while its runner is detached and while a request is open")
    func deliverRefusals() async {
        let f = Self.fixture()
        f.runtime.detach(f.sdk.id)
        await #expect(throws: AgentInputError.runnerDetached(name: "sdk-work")) {
            try await f.router.deliver(sessionID: f.sdk.id, text: "hi", origin: .operatorSend)
        }
        #expect(f.runtime.starts.isEmpty, "a reconnecting runner comes back on its own")
        f.runtime.attach(f.sdk.id, turn: "running", pending: ["request:claude:toolu_1"])
        do {
            try await f.router.deliver(sessionID: f.sdk.id, text: "hi", origin: .operatorSend)
            Issue.record("expected a refusal")
        } catch {
            let message = error.localizedDescription
            #expect(message.contains("request:claude:toolu_1"))
            #expect(message.contains("crow approve"))
            #expect(message.contains("crow answer-question"))
        }
        f.runtime.attach(f.sdk.id)
        await #expect(throws: AgentInputError.emptyMessage) {
            try await f.router.deliver(sessionID: f.sdk.id, text: "\n", origin: .operatorSend)
        }
        #expect(f.runtime.sent.isEmpty)
    }

    @Test("A runtime refusal surfaces as not delivered")
    func deliverRuntimeFailure() async {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id)
        f.runtime.sendError = AgentRuntimeError.unavailable("The runner didn't answer in time.")
        do {
            try await f.router.deliver(sessionID: f.sdk.id, text: "hi", origin: .operatorSend)
            Issue.record("expected a failure")
        } catch {
            #expect(error.localizedDescription.contains("didn't answer in time"))
        }
    }

    // MARK: - Completed and archived sessions (crow#1685)

    func setStatus(_ f: Fixture, _ status: SessionStatus) {
        if let i = f.appState.sessions.firstIndex(where: { $0.id == f.sdk.id }) { f.appState.sessions[i].status = status }
    }

    @Test("The operator's message to a completed session starts its stopped runner, then goes; the session stays completed")
    func completedSessionStartsRunner() async throws {
        let f = Self.fixture()
        setStatus(f, .completed)
        f.runtime.attachOnStart = true
        let receipt = try await f.router.deliver(sessionID: f.sdk.id, text: "one more thing\n", origin: .operatorSend)
        #expect(f.runtime.starts == [f.sdk.id])
        #expect(f.runtime.sent.map(\.text) == ["one more thing"])
        #expect(receipt.commandID == f.runtime.sent.first?.commandID)
        #expect(f.appState.sessions.first { $0.id == f.sdk.id }?.status == .completed)

        // Its runner is up now: the next message goes straight to it.
        try await f.router.deliver(sessionID: f.sdk.id, text: "and another", origin: .operatorSend)
        #expect(f.runtime.starts.count == 1)
        #expect(f.runtime.sent.count == 2)
    }

    @Test("Moved back to active, a session whose runner was stopped starts it for the operator's message too")
    func activeSessionStartsStoppedRunner() async throws {
        let f = Self.fixture()
        f.runtime.attachOnStart = true
        try await f.router.deliver(sessionID: f.sdk.id, text: "hi", origin: .operatorSend)
        #expect(f.runtime.starts == [f.sdk.id])
        #expect(f.runtime.sent.count == 1)
    }

    @Test("A runner being retired is started again: the supervisor's start waits the old one out")
    func stoppingRunnerIsStartedAgain() async throws {
        let f = Self.fixture()
        setStatus(f, .completed)
        f.runtime.detach(f.sdk.id, state: .stopping)
        f.runtime.attachOnStart = true
        try await f.router.deliver(sessionID: f.sdk.id, text: "hi", origin: .operatorSend)
        #expect(f.runtime.starts == [f.sdk.id])
        #expect(f.runtime.sent.count == 1)
    }

    @Test("Crow's own prompts never start a stopped runner: they wait for one")
    func crowPromptsDontStartRunner() async {
        let f = Self.fixture()
        setStatus(f, .completed)
        f.runtime.attachOnStart = true
        for origin in [AgentInputOrigin.autoRespond, .mcp, .quickAction, .heldPrompt, .mergeNotice, .scheduledJob] {
            await #expect(throws: AgentInputError.runnerDetached(name: "sdk-work")) {
                try await f.router.deliver(sessionID: f.sdk.id, text: "hi", mode: .queue, origin: origin)
            }
        }
        #expect(f.runtime.starts.isEmpty)
        #expect(f.runtime.sent.isEmpty)
    }

    @Test("A start that fails says the runner isn't running and why")
    func startFailureSaysWhy() async {
        let f = Self.fixture()
        setStatus(f, .completed)
        f.runtime.startError = AgentRuntimeError.refused("The SDK runtime is off.")
        await #expect(throws: AgentInputError.runnerNotStarted(name: "sdk-work", why: "The SDK runtime is off.")) {
            try await f.router.deliver(sessionID: f.sdk.id, text: "hi", origin: .operatorSend)
        }
        #expect(f.runtime.sent.isEmpty)
    }

    @Test("A runner retired between the check and the send is started again, and the message goes under the same id")
    func retiredMidSendIsResent() async throws {
        let f = Self.fixture()
        setStatus(f, .completed)
        f.runtime.attach(f.sdk.id)
        f.runtime.attachOnStart = true
        f.runtime.stopBeforeNextSends(1)
        let receipt = try await f.router.deliver(sessionID: f.sdk.id, text: "hi", origin: .operatorSend)
        #expect(f.runtime.starts == [f.sdk.id])
        #expect(f.runtime.attempts.count == 2)
        #expect(Set(f.runtime.attempts) == [try #require(receipt.commandID)])
        #expect(f.runtime.sent.count == 1)

        // Crow's own prompt doesn't start one: it hears the runner is gone.
        f.runtime.stopBeforeNextSends(1)
        await #expect(throws: AgentInputError.notDelivered(
            "The SDK runtime didn't take the message: The session's SDK runtime isn't running.")) {
            try await f.router.deliver(sessionID: f.sdk.id, text: "x", mode: .queue, origin: .autoRespond)
        }
        #expect(f.runtime.starts.count == 1)
    }

    @Test("An archived session refuses every message, says it is archived, and starts nothing")
    func archivedSessionRefuses() async {
        let f = Self.fixture()
        setStatus(f, .archived)
        f.runtime.attachOnStart = true
        await #expect(throws: AgentInputError.sessionArchived(name: "sdk-work", id: f.sdk.id)) {
            try await f.router.deliver(sessionID: f.sdk.id, text: "hi", origin: .operatorSend)
        }
        // Even while a runner is still attached, before crowd retires it.
        f.runtime.attach(f.sdk.id)
        do {
            try await f.router.deliver(sessionID: f.sdk.id, text: "hi", origin: .autoRespond)
            Issue.record("expected a refusal")
        } catch {
            let message = error.localizedDescription
            #expect(message.contains("is archived"))
            #expect(!message.contains("isn't attached"))
            #expect(message.contains("crow set-status --session \(f.sdk.id.uuidString) active"))
        }
        #expect(f.runtime.starts.isEmpty)
        #expect(f.runtime.sent.isEmpty)
    }

    // MARK: - Parked sessions (crow#1818)

    static func park(_ f: Fixture, at date: Date? = Date(timeIntervalSince1970: 1_000)) {
        if let i = f.appState.sessions.firstIndex(where: { $0.id == f.sdk.id }) {
            f.appState.sessions[i].agentParkedAt = date
        }
    }

    @Test("A parked session's runner is started for every origin's message, which goes once under its command id",
          arguments: AgentInputOrigin.allCases)
    func parkedSessionWakes(origin: AgentInputOrigin) async throws {
        let f = Self.fixture()
        Self.park(f)
        f.runtime.attachOnStart = true
        let id = UUID()
        let receipt = try await f.router.deliver(
            sessionID: f.sdk.id, text: "CI failed\n", mode: .queue, origin: origin, commandID: id)
        #expect(f.runtime.starts == [f.sdk.id], "one start, resuming the conversation")
        #expect(f.runtime.sent.map(\.text) == ["CI failed"])
        #expect(f.runtime.sent.map(\.commandID) == [id])
        #expect(receipt.commandID == id)
        #expect(f.appState.sessions.first { $0.id == f.sdk.id }?.status == .active, "parking leaves the status alone")
    }

    /// The parked session, as it can be started for typing.
    static func typable(_ change: (inout Session) -> Void = { _ in }) -> Fixture {
        let f = fixture()
        park(f)
        f.appState.sessions[0].harnessConversationID = "conv-1"
        change(&f.appState.sessions[0])
        return f
    }

    @Test("Typing to a parked session starts its agent and is nothing else: no message, no touch, no change")
    func typingStartsParkedSession() async throws {
        let f = Self.typable { $0.status = .inReview }
        f.appState.agentStoppedAt[f.sdk.id] = Date(timeIntervalSince1970: 1_500)
        let before = f.appState.sessions[0]
        let start = try #require(try f.router.operatorIsTyping(sessionID: f.sdk.id))
        #expect(await start.value)
        #expect(f.runtime.warms == [f.sdk.id])
        #expect(f.runtime.starts.isEmpty && f.runtime.attempts.isEmpty && f.runtime.interrupts.isEmpty)
        let after = f.appState.sessions[0]
        let coder = JSONEncoder()
        coder.outputFormatting = .sortedKeys
        #expect(try coder.encode(after) == coder.encode(before))
        #expect(f.appState.agentStoppedAt[f.sdk.id] == Date(timeIntervalSince1970: 1_500), "their Stop holds")
    }

    @Test("A message sent while typing's runner starts waits for it, from any origin, and goes once",
          arguments: [AgentInputOrigin.operatorSend, .autoRespond])
    func messageWaitsForStartingRunner(origin: AgentInputOrigin) async throws {
        let f = Self.typable()
        f.runtime.starting(f.sdk.id, warmed: true)
        f.runtime.attachOnStart = true
        #expect(f.router.isParked(f.sdk.id))
        try await f.router.deliver(sessionID: f.sdk.id, text: "hi", origin: origin)
        #expect(f.runtime.starts == [f.sdk.id])
        #expect(f.runtime.sent.map(\.text) == ["hi"])
    }

    @Test("A runner starting for anything else refuses a message, as before")
    func otherStartsRefuse() async {
        let f = Self.fixture()
        f.runtime.starting(f.sdk.id, warmed: false)
        await #expect(throws: AgentInputError.runnerDetached(name: "sdk-work")) {
            try await f.router.deliver(sessionID: f.sdk.id, text: "hi", origin: .operatorSend)
        }
        #expect(f.runtime.starts.isEmpty)
    }

    @Test("The agent typing started is parked again just as the message goes: it starts another and goes once")
    func messageMeetsTheParkOfAWarmedRunner() async throws {
        let f = Self.typable()
        f.runtime.attach(f.sdk.id)
        f.runtime.attachOnStart = true
        f.runtime.stopBeforeNextSends(1)
        try await f.router.deliver(sessionID: f.sdk.id, text: "hi", origin: .operatorSend)
        #expect(f.runtime.starts == [f.sdk.id])
        #expect(f.runtime.sent.map(\.text) == ["hi"])
    }

    @Test("Typing starts nothing for a session that is put aside, over, stopped, not parked or in a terminal")
    func typingLeavesTheRestAlone() throws {
        let at = Date(timeIntervalSince1970: 2_000)
        let changes: [(String, (inout Session) -> Void)] = [
            ("paused", { $0.status = .paused }), ("completed", { $0.status = .completed }),
            ("archived", { $0.status = .archived }), ("snoozed", { $0.snoozedUntil = SessionSnooze.indefiniteUntil }),
            ("crash-stopped", { $0.agentCrashStoppedAt = at }), ("not parked", { $0.agentParkedAt = nil }),
            ("never ran", { $0.harnessConversationID = nil }), ("in a terminal", { $0.agentRuntime = .terminal }),
        ]
        for (why, change) in changes {
            let f = Self.typable(change)
            let before = f.appState.sessions[0]
            #expect(try f.router.operatorIsTyping(sessionID: f.sdk.id) == nil, "\(why)")
            #expect(f.runtime.warms.isEmpty && f.runtime.starts.isEmpty, "\(why)")
            #expect(f.appState.sessions[0].status == before.status, "\(why)")
            #expect(f.appState.sessions[0].snoozedUntil == before.snoozedUntil, "\(why)")
        }
        let limited = Self.typable()
        limited.appState.hookState(for: limited.sdk.id).runtimeStatus = RuntimeSessionStatus(
            runner: .parked, activity: .idle, agentState: .usageLimited)
        #expect(try limited.router.operatorIsTyping(sessionID: limited.sdk.id) == nil)
        #expect(limited.runtime.warms.isEmpty)
        let f = Self.typable()
        #expect(try f.router.operatorIsTyping(sessionID: f.term.id) == nil)
        #expect(throws: AgentInputError.sessionNotFound) { try f.router.operatorIsTyping(sessionID: UUID()) }
        #expect(f.runtime.warms.isEmpty)
    }

    /// crow#2037 review: only a message from a person or another session runs
    /// a crash-looping agent again; Crow's own, a child's news included, doesn't.
    @Test("A session the crash limit stopped is started only by somebody's message",
          arguments: AgentInputOrigin.allCases, [false, true])
    func crashStoppedSessionWaits(origin: AgentInputOrigin, parked: Bool) async throws {
        let f = Self.fixture()
        if parked { Self.park(f) }
        let i = try #require(f.appState.sessions.firstIndex { $0.id == f.sdk.id })
        f.appState.sessions[i].agentCrashStoppedAt = Date(timeIntervalSince1970: 2_000)
        f.runtime.attachOnStart = true
        let starts = origin == .operatorSend || origin == .session || (origin == .mcp && parked)
        if starts {
            try await f.router.deliver(sessionID: f.sdk.id, text: "hi", mode: .queue, origin: origin)
        } else {
            await #expect(throws: AgentInputError.self) {
                try await f.router.deliver(sessionID: f.sdk.id, text: "hi", mode: .queue, origin: origin)
            }
        }
        #expect(f.runtime.starts == (starts ? [f.sdk.id] : []))
        #expect(f.runtime.sent.count == (starts ? 1 : 0))
    }

    @Test("A runner parked between the check and the send is started again for Crow's prompt, under the same id")
    func parkedMidSendIsResent() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id)
        f.runtime.attachOnStart = true
        // The reaper marks the park before it stops the runner.
        Self.park(f)
        f.runtime.stopBeforeNextSends(1)
        let receipt = try await f.router.deliver(sessionID: f.sdk.id, text: "hi", mode: .queue, origin: .autoRespond)
        #expect(f.runtime.starts == [f.sdk.id])
        #expect(f.runtime.attempts.count == 2)
        #expect(Set(f.runtime.attempts) == [try #require(receipt.commandID)])
        #expect(f.runtime.sent.count == 1)
    }

    @Test("Crow's prompts don't wait on a parked runner; a reconnecting one, a completed or archived session still do")
    func parkedHolds() {
        let f = Self.fixture()
        #expect(f.router.runtimeHold(sessionID: f.sdk.id) == .runnerDetached)
        #expect(!f.router.isParked(f.sdk.id))
        Self.park(f)
        #expect(f.router.isParked(f.sdk.id))
        #expect(f.router.runtimeHold(sessionID: f.sdk.id) == nil, "its delivery starts the runner")
        #expect(!f.router.canDeliver(sessionID: f.sdk.id), "a read starts nothing: no runner is attached")
        #expect(f.runtime.starts.isEmpty)

        f.runtime.detach(f.sdk.id)
        #expect(!f.router.isParked(f.sdk.id), "a reconnecting runner comes back on its own")
        #expect(f.router.runtimeHold(sessionID: f.sdk.id) == .runnerDetached)
        f.runtime.detach(f.sdk.id, state: .stopped)

        for status in [SessionStatus.completed, .archived] {
            setStatus(f, status)
            #expect(!f.router.isParked(f.sdk.id), "\(status) keeps its own rule")
            #expect(f.router.runtimeHold(sessionID: f.sdk.id) == .runnerDetached)
        }
    }

    @Test("A parked session's start that fails says why, and sends nothing")
    func parkedStartFailure() async {
        let f = Self.fixture()
        Self.park(f)
        f.runtime.startError = AgentRuntimeError.refused("The SDK runtime is off.")
        await #expect(throws: AgentInputError.runnerNotStarted(name: "sdk-work", why: "The SDK runtime is off.")) {
            try await f.router.deliver(sessionID: f.sdk.id, text: "hi", mode: .queue, origin: .mergeNotice)
        }
        #expect(f.runtime.sent.isEmpty)
    }

    // MARK: - Holds

    @Test("Crow's prompts wait for a detached runner, an open request and the runner's usage limit, in that order")
    func runtimeHolds() {
        let f = Self.fixture()
        #expect(f.router.runtimeHold(sessionID: f.sdk.id) == .runnerDetached)
        f.runtime.attach(f.sdk.id, pending: ["request:claude:a"])
        f.runtime.limit(f.sdk.id, RuntimeFixtures.limit())
        #expect(f.router.runtimeHold(sessionID: f.sdk.id) == .requestPending)
        f.runtime.attach(f.sdk.id)
        #expect(f.router.runtimeHold(sessionID: f.sdk.id) == .usageLimit)
        #expect(f.router.runtimeUsageLimit(sessionID: f.sdk.id)?.source == .runtime)
        f.runtime.limit(f.sdk.id, nil)
        #expect(f.router.runtimeHold(sessionID: f.sdk.id) == nil)
    }

    @Test("The runner's limit lasts until its reset, or 15 minutes when it gave none; hook state is not read")
    func usageLimitExpires() {
        let f = Self.fixture()
        final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }
        let clock = Clock()
        let router = AgentInputRouter(appState: f.appState, runtime: f.runtime, now: { clock.now })
        f.runtime.attach(f.sdk.id)
        // A Codex-style hook-state limit means nothing for an SDK session.
        f.appState.hookState(for: f.sdk.id).usageLimit = AgentUsageLimit(detectedAt: clock.now, source: .transcript)
        #expect(router.runtimeHold(sessionID: f.sdk.id) == nil)

        f.runtime.limit(f.sdk.id, RuntimeFixtures.limit(since: clock.now, resetsAt: clock.now.addingTimeInterval(600)))
        #expect(router.runtimeHold(sessionID: f.sdk.id) == .usageLimit)
        clock.now = clock.now.addingTimeInterval(600)
        #expect(router.runtimeHold(sessionID: f.sdk.id) == nil, "reset")

        f.runtime.limit(f.sdk.id, RuntimeFixtures.limit(since: clock.now, resetsAt: nil))
        clock.now = clock.now.addingTimeInterval(AgentRunnerInfo.limitWithoutReset - 1)
        #expect(router.runtimeHold(sessionID: f.sdk.id) == .usageLimit)
        clock.now = clock.now.addingTimeInterval(1)
        #expect(router.runtimeHold(sessionID: f.sdk.id) == nil, "a limit with no reset time lapses")
    }

    @Test("A limit the runner reports again stays in force from that report, past its first 15 minutes or a stale reset")
    func usageLimitRenewedByReport() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
        func info(resetsAt: Date?, reportedAt: Date?) -> AgentRunnerInfo {
            AgentRunnerInfo(
                state: .running, connected: true,
                usageLimit: RuntimeFixtures.limit(since: t0, resetsAt: resetsAt), usageLimitReportedAt: reportedAt)
        }
        // No reset, reported again at 14 min: in force until 29 min, not 15.
        let renewed = info(resetsAt: nil, reportedAt: at(14))
        #expect(renewed.usageLimitInForce(at: at(20)) != nil)
        #expect(renewed.usageLimitInForce(at: at(29)) == nil)
        #expect(renewed.usageLimitInForce(at: at(20))?.detectedAt == t0, "still says when it began")
        // A reset ahead at the latest report holds until the reset.
        let ahead = info(resetsAt: at(10), reportedAt: at(5))
        #expect(ahead.usageLimitInForce(at: at(9)) != nil)
        #expect(ahead.usageLimitInForce(at: at(10)) == nil)
        // Reported again after the reset passed: still limited, for 15 min from that report.
        let stale = info(resetsAt: at(10), reportedAt: at(12))
        #expect(stale.usageLimitInForce(at: at(20)) != nil)
        #expect(stale.usageLimitInForce(at: at(27)) == nil)
        // No report time (an older runner board) counts from detectedAt, as before.
        #expect(info(resetsAt: nil, reportedAt: nil).usageLimitInForce(at: at(15)) == nil)
    }

    @Test("The router holds through a renewed limit and releases once it lapses")
    func routerHoldsThroughRenewedLimit() {
        let f = Self.fixture()
        final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }
        let clock = Clock()
        let router = AgentInputRouter(appState: f.appState, runtime: f.runtime, now: { clock.now })
        let t0 = clock.now
        f.runtime.attach(f.sdk.id)
        f.runtime.limit(f.sdk.id, RuntimeFixtures.limit(since: t0, resetsAt: nil))
        clock.now = t0.addingTimeInterval(14 * 60)
        f.runtime.limit(f.sdk.id, RuntimeFixtures.limit(since: t0, resetsAt: nil), reportedAt: clock.now)
        clock.now = t0.addingTimeInterval(20 * 60)
        #expect(router.runtimeHold(sessionID: f.sdk.id) == .usageLimit, "the second report renewed it")
        clock.now = t0.addingTimeInterval(29 * 60)
        #expect(router.runtimeHold(sessionID: f.sdk.id) == nil)
    }

    @Test("agent_runner carries the limit while it lasts")
    func runnerJSONCarriesTheLimit() {
        let limited = AgentRunnerInfo(state: .running, connected: true, usageLimit: RuntimeFixtures.limit())
        #expect(limited.json.objectValue?["usage_limit"]?.objectValue?["source"] == .string("runtime"))
        let lapsed = AgentRunnerInfo(
            state: .running, connected: true,
            usageLimit: RuntimeFixtures.limit(since: Date().addingTimeInterval(-7200), resetsAt: Date().addingTimeInterval(-60)))
        #expect(lapsed.json.objectValue?["usage_limit"] == .null)
        #expect(AgentRunnerInfo.stopped.json.objectValue?["usage_limit"] == .null)
    }

    // MARK: - Requests

    @Test("A request is answerable only while pending, live, and held by the attached runner")
    func answerRefusal() {
        let f = Self.fixture()
        let live = RuntimeFixtures.approval()
        f.runtime.attach(f.sdk.id, pending: [live.requestID])
        #expect(f.router.answerRefusal(live, sessionID: f.sdk.id) == nil)

        let byMessage = RuntimeFixtures.approval(capability: .message)
        #expect(f.router.answerRefusal(byMessage, sessionID: f.sdk.id)?.contains("crow send") == true)

        let resolved = RuntimeFixtures.approval(status: .resolved)
        #expect(f.router.answerRefusal(resolved, sessionID: f.sdk.id)?.contains("not pending") == true)

        f.runtime.attach(f.sdk.id, pending: [])
        #expect(f.router.answerRefusal(live, sessionID: f.sdk.id)?.contains("isn't live") == true)
        f.runtime.detach(f.sdk.id)
        #expect(f.router.answerRefusal(live, sessionID: f.sdk.id)?.contains("isn't live") == true)
    }

    @Test("respond goes to the runtime for an SDK session and is refused for a terminal one")
    func respond() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id)
        try await f.router.respond(
            sessionID: f.sdk.id, requestID: "request:claude:a",
            response: AgentRuntimeResponse(decision: .decline, feedback: "not that"), touch: .approval, origin: .operatorSend)
        #expect(f.runtime.responded == [FakeAgentRuntime.Responded(
            session: f.sdk.id, requestID: "request:claude:a",
            response: AgentRuntimeResponse(decision: .decline, feedback: "not that"))])
        await #expect(throws: AgentInputError.terminalSession(name: "term-work", verb: "answering a request")) {
            try await f.router.respond(
                sessionID: f.term.id, requestID: "x", response: .init(decision: .accept), touch: .approval, origin: .operatorSend)
        }
    }

    @Test("respond takes only the decisions a runner carries out, and passes the caller's command id on")
    func respondDecisions() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id)
        for decision in [AgentRequestDecision.acceptAlways, .unknown("allow")] {
            await #expect(throws: AgentInputError.unsupportedDecision(decision.rawValue)) {
                try await f.router.respond(
                    sessionID: f.sdk.id, requestID: "request:claude:a", response: .init(decision: decision),
                    touch: .approval, origin: .operatorSend)
            }
        }
        #expect(AgentInputError.unsupportedDecision("allow").localizedDescription
            == "decision must be one of accept, accept_for_session, decline, cancel, not allow.")
        #expect(f.runtime.responded.isEmpty, "nothing reached the runner")
        for decision in AgentRequestDecision.runtimeDecisions {
            try await f.router.respond(
                sessionID: f.sdk.id, requestID: "request:claude:a", response: .init(decision: decision),
                touch: .approval, origin: .operatorSend, commandID: "cmd-\(decision.rawValue)")
        }
        #expect(f.runtime.responded.map(\.response.decision) == AgentRequestDecision.runtimeDecisions)
        #expect(f.runtime.respondCommandIDs == ["cmd-accept", "cmd-accept_for_session", "cmd-decline", "cmd-cancel"])
    }

    @Test("answerOnce runs once per command id; a failure is forgotten so a retry runs again")
    func answerOnce() async throws {
        let f = Self.fixture()
        let runs = Counter()
        let body: @Sendable () async throws -> [String: JSONValue] = {
            ["run": .int(await runs.next())]
        }
        let first = try await f.router.answerOnce(commandID: "c1", sessionID: f.sdk.id, body)
        let again = try await f.router.answerOnce(commandID: "c1", sessionID: f.sdk.id, body)
        #expect(first == ["run": .int(1)] && again == first)
        // Concurrent repeats share the one run.
        async let x = f.router.answerOnce(commandID: "c2", sessionID: f.sdk.id, body)
        async let y = f.router.answerOnce(commandID: "c2", sessionID: f.sdk.id, body)
        let (rx, ry) = try await (x, y)
        #expect(rx == ry && rx == ["run": .int(2)])
        // Another session's id is its own; no id always runs.
        _ = try await f.router.answerOnce(commandID: "c1", sessionID: f.term.id, body)
        _ = try await f.router.answerOnce(commandID: nil, sessionID: f.sdk.id, body)
        #expect(await runs.value == 4)
        struct Boom: Error {}
        await #expect(throws: Boom.self) {
            _ = try await f.router.answerOnce(commandID: "c3", sessionID: f.sdk.id) { throw Boom() }
        }
        #expect(try await f.router.answerOnce(commandID: "c3", sessionID: f.sdk.id, body) == ["run": .int(5)])
    }

    // MARK: - Interrupt

    @Test("interrupt: a running turn is interrupted, an idle one left alone, force kills either")
    func interrupt() async throws {
        let f = Self.fixture()
        #expect(try await f.router.interrupt(sessionID: f.sdk.id, force: false, origin: .operatorSend) == .idle,
                "no runner")
        #expect(try await f.router.interrupt(sessionID: f.sdk.id, force: true, origin: .operatorSend) == .idle,
                "no runner to force-stop")
        f.runtime.attach(f.sdk.id, turn: "idle")
        #expect(try await f.router.interrupt(sessionID: f.sdk.id, force: false, origin: .operatorSend) == .idle)
        #expect(f.runtime.interrupts.isEmpty)
        f.runtime.attach(f.sdk.id, turn: "running")
        #expect(try await f.router.interrupt(sessionID: f.sdk.id, force: false, origin: .operatorSend)
            == .interruptRequested)
        #expect(f.runtime.interrupts == [f.sdk.id])
        #expect(try await f.router.interrupt(sessionID: f.sdk.id, force: true, origin: .operatorSend) == .forceStopped)
        #expect(f.runtime.forceStops == [f.sdk.id])
        await #expect(throws: AgentInputError.terminalSession(name: "term-work", verb: "interrupt")) {
            try await f.router.interrupt(sessionID: f.term.id, force: false, origin: .operatorSend)
        }
    }
}

// MARK: - Auto-respond through the route

/// Crow-generated prompts reach SDK sessions as `queue` messages, held while
/// the runner isn't attached, a request is pending or a usage limit is in
/// force, and released when each clears.
@Suite("Agent input route: auto-respond to SDK sessions (crow#1623)")
@MainActor
struct AgentInputRouterAutoRespondTests {
    @MainActor
    struct Fixture {
        let base: AgentInputRouterTests.Fixture
        let coordinator: AutoRespondCoordinator
        var appState: AppState { base.appState }
        var runtime: FakeAgentRuntime { base.runtime }
        var sdk: Session { base.sdk }

        func transition(_ kind: PRStatusTransition.Kind, pr: Int) -> PRStatusTransition {
            PRStatusTransition(
                kind: kind, sessionID: sdk.id, prURL: "https://github.com/corveil/crow/pull/\(pr)", prNumber: pr)
        }

        func linkPR(_ pr: Int = 7) {
            appState.links[sdk.id] = [SessionLink(
                sessionID: sdk.id, label: "PR #\(pr)",
                url: "https://github.com/corveil/crow/pull/\(pr)", linkType: .pr)]
        }
    }

    static func fixture() -> Fixture {
        let base = AgentInputRouterTests.fixture()
        let coordinator = AutoRespondCoordinator(
            appState: base.appState, providerManager: ProviderManager(),
            settingsProvider: { AutoRespondSettings(respondToChangesRequested: true, respondToFailedChecks: true) },
            delivery: .init(router: base.router))
        return Fixture(base: base, coordinator: coordinator)
    }

    /// Let the coordinator's runtime sends finish.
    private func settle(_ f: Fixture, until done: @MainActor () -> Bool = { false }) async {
        for _ in 0..<200 {
            if done() { return }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func settled(_ f: Fixture) async {
        await settle(f) { f.coordinator.inFlight[f.sdk.id] == nil }
    }

    @Test("A CI failure goes to an attached SDK session as one queued message, with no terminal")
    func dispatchSendsQueued() async {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        f.coordinator.handle([f.transition(.checksFailing, pr: 7)])
        await settled(f)
        #expect(f.runtime.sent.count == 1)
        #expect(f.runtime.sent.first?.mode == .queue)
        #expect(f.runtime.sent.first?.text.contains("failing CI checks on PR #7") == true)
        #expect(f.runtime.sent.first?.text.hasSuffix("\n") == false, "the terminal's Enter is dropped")
        #expect(f.coordinator.held[f.sdk.id] == nil)
        #expect(f.base.pane.typed.isEmpty)
    }

    @Test("Held while the runner is detached; released, one at a time and in order, once it attaches")
    func holdUntilRunnerAttaches() async {
        let f = Self.fixture()
        f.coordinator.handle([f.transition(.checksFailing, pr: 1), f.transition(.changesRequested, pr: 2)])
        await settled(f)
        #expect(f.runtime.sent.isEmpty)
        #expect(f.coordinator.held[f.sdk.id]?.map(\.reason) == [.runnerDetached, .runnerDetached])
        f.coordinator.releaseRuntimeHolds()
        #expect(f.runtime.sent.isEmpty, "still detached")

        f.runtime.attach(f.sdk.id)
        f.coordinator.releaseRuntimeHolds()
        await settle(f) { f.runtime.sent.count == 2 && f.coordinator.inFlight[f.sdk.id] == nil }
        #expect(f.runtime.sent.map { $0.text.contains("pull/1") } == [true, false], "oldest first")
        #expect(f.runtime.sent.map(\.mode) == [.queue, .queue])
        #expect(f.coordinator.held[f.sdk.id] == nil)
    }

    @Test("Held while a request is pending; released once it resolves")
    func holdWhileRequestPending() async {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running", pending: ["request:claude:toolu_1"])
        f.coordinator.handle([f.transition(.checksFailing, pr: 3)])
        await settled(f)
        #expect(f.runtime.sent.isEmpty)
        #expect(f.coordinator.held[f.sdk.id]?.first?.reason == .requestPending)
        f.runtime.attach(f.sdk.id, turn: "running")
        f.coordinator.releaseRuntimeHolds()
        await settle(f) { f.runtime.sent.count == 1 }
        #expect(f.runtime.sent.count == 1)
        #expect(f.coordinator.held[f.sdk.id] == nil)
    }

    @Test("Held while the runner's usage limit is in force; released once it clears, and never dropped by the Codex monitor")
    func holdWhileUsageLimited() async {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id)
        f.runtime.limit(f.sdk.id, RuntimeFixtures.limit())
        f.coordinator.handle([f.transition(.checksFailing, pr: 4)])
        await settled(f)
        #expect(f.coordinator.held[f.sdk.id]?.first?.reason == .usageLimit)
        // The Codex usage-limit monitor drops non-Codex sessions' limit holds;
        // an SDK session's are this route's to release.
        UsageLimitMonitor(appState: f.appState, autoRespond: f.coordinator).tick()
        #expect(f.coordinator.held[f.sdk.id]?.count == 1)
        f.coordinator.releaseRuntimeHolds()
        #expect(f.runtime.sent.isEmpty)
        f.runtime.limit(f.sdk.id, nil)
        f.coordinator.releaseRuntimeHolds()
        await settle(f) { f.runtime.sent.count == 1 }
        #expect(f.runtime.sent.count == 1)
    }

    @Test("A message the runtime refuses is requeued and sent again; one it keeps refusing is dropped")
    func requeueOnRefusal() async {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id)
        f.runtime.refuseNextSends(1)
        f.coordinator.handle([f.transition(.checksFailing, pr: 5)])
        await settled(f)
        #expect(f.runtime.sent.isEmpty)
        #expect(f.coordinator.held[f.sdk.id]?.first?.runtimeAttempts == 1, "requeued, not dropped")
        f.coordinator.releaseRuntimeHolds()
        await settle(f) { f.runtime.sent.count == 1 }
        #expect(f.runtime.sent.count == 1)
        #expect(f.coordinator.held[f.sdk.id] == nil)
        // The runner replays a refusal for the same id, so the retry needed a new one.
        #expect(f.runtime.attempts.count == 2)
        #expect(Set(f.runtime.attempts).count == 2)

        f.runtime.refuseNextSends(AutoRespondCoordinator.maxRuntimeAttempts)
        f.coordinator.handle([f.transition(.checksFailing, pr: 6)])
        for _ in 0..<AutoRespondCoordinator.maxRuntimeAttempts {
            await settled(f)
            f.coordinator.releaseRuntimeHolds()
        }
        await settled(f)
        #expect(f.coordinator.held[f.sdk.id] == nil, "given up after \(AutoRespondCoordinator.maxRuntimeAttempts)")
        #expect(f.runtime.sent.count == 1)
    }

    @Test("A send whose ack is lost after the runner applied it is resent under the same id, and applied once")
    func resendKeepsTheCommandID() async {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id)
        f.runtime.loseNextAcks(1)
        f.coordinator.handle([f.transition(.checksFailing, pr: 10)])
        await settled(f)
        #expect(f.runtime.sent.count == 1, "the runner has it")
        #expect(f.coordinator.held[f.sdk.id]?.first?.runtimeAttempts == 1, "but Crow heard an error and requeued it")
        f.coordinator.releaseRuntimeHolds()
        await settle(f) { f.coordinator.held[f.sdk.id] == nil && f.coordinator.inFlight[f.sdk.id] == nil }
        #expect(f.runtime.attempts.count == 2)
        #expect(Set(f.runtime.attempts).count == 1, "one command id across both attempts")
        #expect(f.runtime.sent.count == 1, "applied once, so the agent never sees it twice")
        #expect(f.coordinator.held[f.sdk.id] == nil)

        // Two different prompts are two messages.
        f.coordinator.handle([f.transition(.changesRequested, pr: 10)])
        await settle(f) { f.runtime.sent.count == 2 && f.coordinator.inFlight[f.sdk.id] == nil }
        #expect(Set(f.runtime.sent.map(\.commandID)).count == 2)
    }

    @Test("The release loop logs why a prompt still waits once, and again only when the reason changes")
    func stillHeldLoggedOnChange() async {
        let f = Self.fixture()
        var lines: [String] = []
        f.coordinator.logStillHeld = { lines.append($0) }
        f.coordinator.handle([f.transition(.checksFailing, pr: 11)])
        await settled(f)
        for _ in 0..<50 { f.coordinator.releaseRuntimeHolds() }
        #expect(lines.count == 1)
        #expect(lines.first?.contains("runner isn't attached") == true)

        f.runtime.attach(f.sdk.id, pending: ["request:claude:q"])
        for _ in 0..<50 { f.coordinator.releaseRuntimeHolds() }
        #expect(lines.count == 2, "the reason changed")
        #expect(lines.last?.contains("approval or question") == true)
        #expect(f.coordinator.held[f.sdk.id]?.first?.reason == .requestPending, "the held reason follows the hold")

        f.runtime.attach(f.sdk.id)
        f.coordinator.releaseRuntimeHolds()
        await settle(f) { f.runtime.sent.count == 1 }
        #expect(lines.count == 2, "released, nothing more to say")
    }

    @Test("Quick actions: sent to an attached runner, held with the reason otherwise")
    func quickActions() async {
        let f = Self.fixture()
        f.linkPR()
        #expect(f.coordinator.dispatchManual(action: .fixChecks, sessionID: f.sdk.id) == .heldForRunner)
        f.runtime.attach(f.sdk.id, pending: ["request:claude:q"])
        #expect(f.coordinator.dispatchManual(action: .addressChanges, sessionID: f.sdk.id) == .heldForRequest)
        f.runtime.attach(f.sdk.id)
        f.runtime.limit(f.sdk.id, RuntimeFixtures.limit())
        #expect(f.coordinator.dispatchManual(action: .fixConflicts, sessionID: f.sdk.id) == .heldForUsageLimit)
        #expect(QuickActionDispatchResult.heldForRunner.isHeld)
        #expect(QuickActionDispatchResult.heldForRequest.skipReason?.contains("approval or question") == true)

        // A fresh session with nothing held goes straight out.
        let g = Self.fixture()
        g.linkPR()
        g.runtime.attach(g.sdk.id)
        #expect(g.coordinator.dispatchManual(action: .fixChecks, sessionID: g.sdk.id) == .sent)
        await settled(g)
        #expect(g.runtime.sent.first?.mode == .queue)
    }

    @Test("A prompt behind one still in flight waits its turn, reports sent, and isn't blamed on the runner")
    func queuedBehindInFlight() async {
        let f = Self.fixture()
        f.linkPR()
        f.runtime.attach(f.sdk.id, turn: "running")
        #expect(f.coordinator.dispatchManual(action: .fixChecks, sessionID: f.sdk.id) == .sent)
        // The first is still in flight: the runtime hasn't answered yet.
        #expect(f.coordinator.dispatchManual(action: .addressChanges, sessionID: f.sdk.id) == .sent)
        #expect(f.coordinator.held[f.sdk.id]?.map(\.reason) == [.queuedBehind])
        await settle(f) { f.runtime.sent.count == 2 && f.coordinator.inFlight[f.sdk.id] == nil }
        #expect(f.runtime.sent.count == 2)
        #expect(f.coordinator.held[f.sdk.id] == nil)
    }

    @Test("A re-review's anchor is recorded once the runtime accepts it")
    func reReviewAnchorOnAccept() async {
        let f = Self.fixture()
        f.linkPR()
        if let i = f.appState.sessions.firstIndex(where: { $0.id == f.sdk.id }) {
            f.appState.sessions[i].kind = .review
        }
        f.appState.prStatus[f.sdk.id] = PRStatus(headSha: "abc1234def")
        f.runtime.attach(f.sdk.id)
        #expect(f.coordinator.dispatchManual(action: .reReview, sessionID: f.sdk.id) == .sent)
        await settled(f)
        #expect(f.appState.sessions.first(where: { $0.id == f.sdk.id })?.lastReRequestedHeadSha == "abc1234def")
    }

    @Test("An SDK review's re-review carries the skill, never a path in its clone (crow#1635)")
    func sdkReReviewCarriesTheSkill() async {
        let f = Self.fixture()
        f.linkPR()
        if let i = f.appState.sessions.firstIndex(where: { $0.id == f.sdk.id }) {
            f.appState.sessions[i].kind = .review
        }
        f.appState.worktrees[f.sdk.id] = [SessionWorktree(
            sessionID: f.sdk.id, repoName: "crow", repoPath: "/dev/crow-reviews/crow-pr-7",
            worktreePath: "/dev/crow-reviews/crow-pr-7", branch: "fix", isPrimary: true)]
        f.runtime.attach(f.sdk.id)
        #expect(f.coordinator.dispatchManual(action: .reReview, sessionID: f.sdk.id) == .sent)
        await settled(f)
        let text = f.runtime.sent.first?.text ?? ""
        let brief = ReviewSessionController.sdkReviewBrief(
            prURL: "https://github.com/corveil/crow/pull/7", agentKind: .claudeCode,
            reviewBlocking: ReviewSeverity.defaultBlocking, reviewInstructions: nil)
        #expect(text.contains("its full text follows this paragraph"))
        #expect(text.contains(brief))
        #expect(!text.contains("/dev/crow-reviews/crow-pr-7"))
    }

    @Test("A session moved back to its terminal: what was held for the runtime waits for the agent in the pane")
    func backOnTerminal() async {
        let f = Self.fixture()
        f.coordinator.handle([f.transition(.checksFailing, pr: 8)])
        await settled(f)
        #expect(f.coordinator.held[f.sdk.id]?.first?.reason == .runnerDetached)
        if let i = f.appState.sessions.firstIndex(where: { $0.id == f.sdk.id }) {
            f.appState.sessions[i].agentRuntime = .terminal
        }
        f.coordinator.releaseRuntimeHolds()
        #expect(f.coordinator.held[f.sdk.id]?.first?.reason == .agentExited)
        #expect(f.runtime.sent.isEmpty)
    }

    @Test("The merge notice goes to an attached SDK session as a queued message")
    func mergeNotice() async {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id)
        #expect(f.coordinator.notifyAgentOfMerge(
            sessionID: f.sdk.id, prNumber: 7, prURL: "https://github.com/corveil/crow/pull/7", branch: "feature/x"))
        await settled(f)
        #expect(f.runtime.sent.first?.text.contains("feature/x") == true)
        #expect(f.runtime.sent.first?.mode == .queue)

        let g = Self.fixture()
        #expect(!g.coordinator.notifyAgentOfMerge(
            sessionID: g.sdk.id, prNumber: 7, prURL: "https://github.com/corveil/crow/pull/7", branch: "feature/x"),
                "held, not sent")
        #expect(g.coordinator.held[g.sdk.id]?.count == 1)
    }

    // MARK: Parked sessions (crow#1818)

    private func parked() -> Fixture {
        let f = Self.fixture()
        AgentInputRouterTests.park(f.base)
        f.runtime.attachOnStart = true
        return f
    }

    @Test("A parked session's CI failure, change request and failed self-review start its runner once and each go once")
    func parkedAutoRespondWakes() async {
        let f = parked()
        f.coordinator.handle([
            f.transition(.checksFailing, pr: 1), f.transition(.changesRequested, pr: 2),
            f.transition(.selfReviewFailed, pr: 3),
        ])
        await settle(f) { f.runtime.sent.count == 3 && f.coordinator.inFlight[f.sdk.id] == nil }
        #expect(f.runtime.starts == [f.sdk.id])
        #expect(f.runtime.sent.map { $0.text.contains("pull/1") } == [true, false, false], "oldest first")
        #expect(f.runtime.sent.last?.text.contains("self-review") == true)
        #expect(Set(f.runtime.sent.map(\.commandID)).count == 3)
        #expect(f.coordinator.held[f.sdk.id] == nil)
    }

    @Test("A prompt held before the session parked goes on the next release, starting the runner")
    func parkedReleasesHeld() async {
        let f = Self.fixture()
        f.coordinator.handle([f.transition(.checksFailing, pr: 4)])
        await settled(f)
        #expect(f.coordinator.held[f.sdk.id]?.map(\.reason) == [.runnerDetached])
        let id = f.coordinator.held[f.sdk.id]?.first?.commandID

        AgentInputRouterTests.park(f.base)
        f.runtime.attachOnStart = true
        f.coordinator.releaseRuntimeHolds()
        await settle(f) { f.runtime.sent.count == 1 && f.coordinator.inFlight[f.sdk.id] == nil }
        #expect(f.runtime.starts == [f.sdk.id])
        #expect(f.runtime.sent.map(\.commandID) == [id].compactMap { $0 }, "under the id it was held with")
        #expect(f.coordinator.held[f.sdk.id] == nil)
    }

    @Test("A quick action and the merge notice to a parked session go now, starting its runner")
    func parkedQuickActionAndMergeNotice() async {
        let f = parked()
        f.linkPR()
        #expect(f.coordinator.dispatchManual(action: .fixChecks, sessionID: f.sdk.id) == .sent)
        await settled(f)
        #expect(f.runtime.starts == [f.sdk.id])
        #expect(f.runtime.sent.count == 1)

        let g = parked()
        #expect(g.coordinator.notifyAgentOfMerge(
            sessionID: g.sdk.id, prNumber: 7, prURL: "https://github.com/corveil/crow/pull/7", branch: "feature/x"))
        await settled(g)
        #expect(g.runtime.starts == [g.sdk.id])
        #expect(g.runtime.sent.first?.text.contains("feature/x") == true)
    }

    @Test("Auto-respond keeps a runner up while a prompt is in flight or held for anything but the runner")
    func keepsRunnerUp() async {
        let f = Self.fixture()
        #expect(!f.coordinator.keepsRunnerUp(sessionID: f.sdk.id))
        f.coordinator.handle([f.transition(.checksFailing, pr: 5)])
        await settled(f)
        #expect(f.coordinator.held[f.sdk.id]?.first?.reason == .runnerDetached)
        #expect(!f.coordinator.keepsRunnerUp(sessionID: f.sdk.id), "held only for the runner")

        let g = Self.fixture()
        g.runtime.attach(g.sdk.id, pending: ["request:claude:q"])
        g.coordinator.handle([g.transition(.checksFailing, pr: 6)])
        await settled(g)
        #expect(g.coordinator.held[g.sdk.id]?.first?.reason == .requestPending)
        #expect(g.coordinator.keepsRunnerUp(sessionID: g.sdk.id))

        let h = Self.fixture()
        h.runtime.attach(h.sdk.id)
        // The send runs on a task of its own: until it is answered, the
        // prompt is in flight.
        h.coordinator.handle([h.transition(.checksFailing, pr: 7)])
        #expect(h.coordinator.inFlight[h.sdk.id] != nil)
        #expect(h.coordinator.keepsRunnerUp(sessionID: h.sdk.id), "in flight")
        await settled(h)
        #expect(!h.coordinator.keepsRunnerUp(sessionID: h.sdk.id))
    }

    @Test("Terminal sessions keep their managed-terminal delivery through the same Delivery")
    func terminalUnchanged() {
        let f = Self.fixture()
        f.coordinator.handle([PRStatusTransition(
            kind: .checksFailing, sessionID: f.base.term.id,
            prURL: "https://github.com/corveil/crow/pull/9", prNumber: 9)])
        #expect(f.base.pane.typed.count == 1)
        #expect(f.base.pane.typed.first?.0 == f.base.managed.id)
        #expect(f.base.pane.typed.first?.1.hasSuffix("\n") == true)
        #expect(f.runtime.sent.isEmpty)
    }
}

// MARK: - approve, interrupt and answer-question RPCs

@Suite("Agent input route: approve, interrupt, answer-question (crow#1623)")
@MainActor
struct AgentInputRouterRPCTests {
    struct Fixture {
        let base: AgentInputRouterTests.Fixture
        let handlers: [String: CommandRouter.Handler]
        var sdk: Session { base.sdk }
        var runtime: FakeAgentRuntime { base.runtime }
        var requests: FakeRequestSource { base.requests }
    }

    static let grant = UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!
    static let caller = MCPCaller(kind: .oauth, credentialID: grant, tokenID: UUID(),
                                  label: "Claude", tokenPrefix: "AbCd1234")

    static func fixture() -> Fixture {
        let base = AgentInputRouterTests.fixture()
        var handlers = makeEngineAgentInputHandlers(inputRouter: base.router, mcpRateLimiter: MCPRateLimiter())
        handlers.merge(makeEngineChatHandlers(
            appState: base.appState, mcpRateLimiter: MCPRateLimiter(), inputRouter: base.router)) { a, _ in a }
        return Fixture(base: base, handlers: handlers)
    }

    private func call(
        _ f: Fixture, _ method: String, _ params: [String: JSONValue], mcp tool: String? = nil
    ) async throws -> [String: JSONValue] {
        var params = params
        params["session_id"] = params["session_id"] ?? .string(f.sdk.id.uuidString)
        if let tool { params[MCPWriteOrigin.paramKey] = MCPWriteOrigin(caller: Self.caller, tool: tool).json }
        return try await f.handlers[method]!(params)
    }

    private func expectError(
        _ f: Fixture, _ method: String, _ params: [String: JSONValue], mcp tool: String? = nil,
        containing needle: String, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            _ = try await call(f, method, params, mcp: tool)
            Issue.record("expected an error containing \"\(needle)\"", sourceLocation: sourceLocation)
        } catch {
            #expect(error.localizedDescription.contains(needle),
                    "\"\(error.localizedDescription)\" should contain \"\(needle)\"", sourceLocation: sourceLocation)
        }
    }

    // MARK: approve

    @Test("approve answers the one open approval and returns its id and decision")
    func approveTheOneOpen() async throws {
        let f = Self.fixture()
        let approval = RuntimeFixtures.approval()
        f.requests.set(f.sdk.id, [RuntimeFixtures.question(), approval])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [approval.requestID, "request:claude:toolu_pet"])
        let result = try await call(f, "approve", ["decision": .string("accept-for-session")])
        #expect(result == [
            "session_id": .string(f.sdk.id.uuidString),
            "request_id": .string(approval.requestID),
            "decision": .string("accept_for_session"),
        ])
        #expect(f.runtime.responded.first?.response == AgentRuntimeResponse(decision: .acceptForSession))
    }

    @Test("approve: message only with decline, and it reaches the agent as feedback")
    func approveDeclineMessage() async throws {
        let f = Self.fixture()
        let approval = RuntimeFixtures.approval()
        f.requests.set(f.sdk.id, [approval])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [approval.requestID])
        await expectError(f, "approve", ["decision": .string("accept"), "message": .string("no")],
                          containing: "only with decision decline")
        _ = try await call(f, "approve", [
            "request_id": .string(approval.requestID), "decision": .string("decline"), "message": .string("use rg"),
        ])
        #expect(f.runtime.responded.first?.response == AgentRuntimeResponse(decision: .decline, feedback: "use rg"))
    }

    @Test("approve takes always and feedback, the web view's names for Always allow and decline feedback")
    func approveAliases() async throws {
        let f = Self.fixture()
        let approval = RuntimeFixtures.approval()
        f.requests.set(f.sdk.id, [approval])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [approval.requestID])
        for name in ["always", "acceptForSession"] {
            let result = try await call(f, "approve", ["decision": .string(name)])
            #expect(result["decision"] == .string("accept_for_session"))
        }
        _ = try await call(f, "approve", ["decision": .string("decline"), "feedback": .string("use ls -la")])
        #expect(f.runtime.responded.last?.response == AgentRuntimeResponse(decision: .decline, feedback: "use ls -la"))
        await expectError(f, "approve", [
            "decision": .string("decline"), "feedback": .string("a"), "message": .string("b"),
        ], containing: "not both")
        await expectError(f, "approve", ["decision": .string("cancel"), "feedback": .string("a")],
                          containing: "only with decision decline")
        for bad in ["allow", "accept_always", "yes"] {
            await expectError(f, "approve", ["decision": .string(bad)],
                              containing: "decision must be one of accept, always (accept-for-session), decline, cancel")
        }
        #expect(f.runtime.responded.count == 3)
    }

    @Test("approve: a repeat of a command id is a no-op that returns the first answer")
    func approveCommandIDOnce() async throws {
        let f = Self.fixture()
        let approval = RuntimeFixtures.approval()
        f.requests.set(f.sdk.id, [approval])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [approval.requestID])
        let id = "0A1B2C3D-0000-4000-8000-0000000000AA"
        let first = try await call(f, "approve", ["decision": .string("accept"), "command_id": .string(id)])
        // The fake leaves the request pending, so only the id stops a second answer.
        let again = try await call(f, "approve", ["decision": .string("accept"), "command_id": .string(id)])
        #expect(again == first)
        #expect(f.runtime.responded.count == 1)
        #expect(f.runtime.respondCommandIDs == [id.lowercased()], "the runner gets the browser's id")
        // A fresh id is a fresh answer.
        _ = try await call(f, "approve", [
            "decision": .string("accept"), "command_id": .string("0a1b2c3d-0000-4000-8000-0000000000bb"),
        ])
        #expect(f.runtime.responded.count == 2)
        await expectError(f, "approve", ["decision": .string("accept"), "command_id": .string("click-1")],
                          containing: "command_id must be a UUID")
    }

    @Test("approve fills in an MCP server's form: answers by question id, with accept only (crow#1873)")
    func approveFillsAForm() async throws {
        let f = Self.fixture()
        // A form that needs answers offers no one-click accept; accept with them is taken.
        var form = RuntimeFixtures.approval(
            "request:codex:th:call_m#elicitation-1", kind: .mcpElicitation, offered: [.decline, .cancel])
        form.questions = [
            AgentRuntimeQuestion(id: "team", question: "Which team?", multiSelect: false,
                                 options: [AgentRuntimeQuestionOption(label: "Platform"), AgentRuntimeQuestionOption(label: "Web")]),
            AgentRuntimeQuestion(id: "count", question: "How many", multiSelect: false, options: []),
            AgentRuntimeQuestion(id: "labels", question: "labels", multiSelect: true,
                                 options: [AgentRuntimeQuestionOption(label: "bug"), AgentRuntimeQuestionOption(label: "chore")]),
        ]
        let plain = RuntimeFixtures.approval("request:claude:plain")
        f.requests.set(f.sdk.id, [form, plain])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [form.requestID, plain.requestID])
        // A string or a list of strings, trimmed. A field left blank is sent
        // empty, not dropped: the operator emptied it, so it doesn't get its
        // default (crow#1873 review).
        _ = try await call(f, "approve", [
            "request_id": .string(form.requestID), "decision": .string("accept"),
            "answers": .object([
                "team": .string(" Web "), "count": .string("  "),
                "labels": .array([.string("bug"), .string("chore")]),
            ]),
        ])
        #expect(f.runtime.responded.last?.response == AgentRuntimeResponse(
            decision: .accept, answers: ["team": ["Web"], "count": [], "labels": ["bug", "chore"]]))
        await expectError(f, "approve", [
            "request_id": .string(form.requestID), "decision": .string("accept"), "answers": .object(["skip": .string("  ")]),
        ], containing: "has no question skip")

        await expectError(f, "approve", [
            "request_id": .string(form.requestID), "decision": .string("decline"), "answers": .object(["team": .string("Web")]),
        ], containing: "answers go only with decision accept")
        await expectError(f, "approve", [
            "request_id": .string(form.requestID), "decision": .string("accept"), "answers": .object(["owner": .string("me")]),
        ], containing: "has no question owner. Its questions: team, count, labels.")
        await expectError(f, "approve", [
            "request_id": .string(plain.requestID), "decision": .string("accept"), "answers": .object(["team": .string("Web")]),
        ], containing: "has no form to fill in")
        for bad: JSONValue in [.string("Web"), .object(["team": .int(2)]), .object(["team": .array([.bool(true)])])] {
            await expectError(f, "approve", [
                "request_id": .string(form.requestID), "decision": .string("accept"), "answers": bad,
            ], containing: "answers maps each question id to a string or a list of strings")
        }
        #expect(f.runtime.responded.count == 1)
    }

    @Test("approve refuses none, several, a question, a terminal session, a dead request and an unoffered Always allow")
    func approveRefusals() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        await expectError(f, "approve", ["decision": .string("accept")], containing: "no open approval")

        let a = RuntimeFixtures.approval("request:claude:a")
        let b = RuntimeFixtures.approval("request:claude:b")
        f.requests.set(f.sdk.id, [a, b, RuntimeFixtures.question()])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [a.requestID, b.requestID])
        await expectError(f, "approve", ["decision": .string("accept")],
                          containing: "2 open approvals: request:claude:a, request:claude:b")
        await expectError(f, "approve", ["decision": .string("accept"), "request_id": .string("request:claude:toolu_pet")],
                          containing: "crow answer-question")
        await expectError(f, "approve", ["decision": .string("accept"), "request_id": .string("request:claude:gone")],
                          containing: "isn't pending")

        let byMessage = RuntimeFixtures.approval("request:claude:old", capability: .message)
        f.requests.set(f.sdk.id, [byMessage])
        await expectError(f, "approve", ["decision": .string("accept")], containing: "crow send")

        let noAlways = RuntimeFixtures.approval("request:claude:c", offered: [.accept, .decline, .cancel])
        f.requests.set(f.sdk.id, [noAlways])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [noAlways.requestID])
        await expectError(f, "approve", ["decision": .string("accept-for-session")], containing: "doesn't offer")

        await expectError(f, "approve", [
            "session_id": .string(f.base.term.id.uuidString), "decision": .string("accept"),
        ], containing: "runs its agent in a terminal")
        await expectError(f, "approve", ["decision": .string("maybe")], containing: "decision must be")
        #expect(f.runtime.responded.isEmpty)
    }

    @Test("approve_request over MCP: never Always allow, and the feedback is marked")
    func approveOverMCP() async throws {
        let f = Self.fixture()
        let approval = RuntimeFixtures.approval()
        f.requests.set(f.sdk.id, [approval])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [approval.requestID])
        await expectError(f, "approve", ["decision": .string("accept-for-session")], mcp: "approve_request",
                          containing: "stays with the operator")
        _ = try await call(f, "approve", ["decision": .string("decline"), "message": .string("stop")],
                           mcp: "approve_request")
        #expect(f.runtime.responded.first?.response.feedback == "[via MCP: Claude 1a2b3c4d] stop")

        f.runtime.detach(f.sdk.id)
        await expectError(f, "approve", ["decision": .string("accept")], mcp: "approve_request",
                          containing: "runner isn't attached")
        if let i = f.base.appState.sessions.firstIndex(where: { $0.id == f.sdk.id }) {
            f.base.appState.sessions[i].mcpWritesBlocked = true
        }
        await expectError(f, "approve", ["decision": .string("accept")], mcp: "approve_request",
                          containing: "blocked MCP writes")
    }

    @Test("A request the runner holds but the store hasn't recorded is named, with crow interrupt as the way out")
    func unrecordedRequest() async {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running", pending: ["request:claude:toolu_unseen"])
        await expectError(f, "approve", ["decision": .string("accept")], containing: "request:claude:toolu_unseen")
        await expectError(f, "approve", ["decision": .string("accept")], containing: "crow interrupt")
        await expectError(f, "answer-question", ["answers": Self.twoAnswers], containing: "crow interrupt")
        await expectError(f, "answer-question", [
            "request_id": .string("request:claude:toolu_unseen"), "answers": Self.twoAnswers,
        ], containing: "isn't recorded")
        #expect(f.runtime.responded.isEmpty)
    }

    @Test("approve_request and interrupt_session refuse the primary Manager and closed sessions, as send_prompt does")
    func mcpSessionRules() async throws {
        let f = Self.fixture()
        let approval = RuntimeFixtures.approval()
        var primary = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager, agentKind: .claudeCode)
        primary.agentRuntime = .sdk
        f.base.appState.sessions.append(primary)
        f.requests.set(primary.id, [approval])
        f.runtime.attach(primary.id, turn: "running", pending: [approval.requestID])
        let onPrimary: [String: JSONValue] = ["session_id": .string(primary.id.uuidString), "decision": .string("accept")]
        await expectError(f, "approve", onPrimary, mcp: "approve_request", containing: "primary Manager")
        await expectError(f, "interrupt", ["session_id": .string(primary.id.uuidString)], mcp: "interrupt_session",
                          containing: "primary Manager")
        // The operator still can.
        _ = try await call(f, "approve", onPrimary)

        f.requests.set(f.sdk.id, [approval])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [approval.requestID])
        if let i = f.base.appState.sessions.firstIndex(where: { $0.id == f.sdk.id }) {
            f.base.appState.sessions[i].status = .completed
        }
        await expectError(f, "approve", ["decision": .string("accept")], mcp: "approve_request", containing: "completed")
        await expectError(f, "interrupt", [:], mcp: "interrupt_session", containing: "completed")
        #expect(f.runtime.interrupts.isEmpty)
    }

    // MARK: interrupt

    @Test("interrupt: requested for a running turn, a no-op when idle, force kills, terminal sessions refused")
    func interruptRPC() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "idle")
        var result = try await call(f, "interrupt", [:])
        #expect(result["outcome"] == .string("idle"))
        #expect(result["interrupted"] == .bool(false))
        f.runtime.attach(f.sdk.id, turn: "running")
        result = try await call(f, "interrupt", [:])
        #expect(result["outcome"] == .string("interrupt_requested"))
        result = try await call(f, "interrupt", ["force": .bool(true)])
        #expect(result["outcome"] == .string("force_stopped"))
        #expect(f.runtime.interrupts.count == 1)
        #expect(f.runtime.forceStops.count == 1)
        await expectError(f, "interrupt", ["session_id": .string(f.base.term.id.uuidString)],
                          containing: "runs its agent in a terminal")
    }

    @Test("interrupt_session over MCP has no force stop")
    func interruptOverMCP() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        await expectError(f, "interrupt", ["force": .bool(true)], mcp: "interrupt_session",
                          containing: "stays with the operator")
        #expect(f.runtime.forceStops.isEmpty)
        let result = try await call(f, "interrupt", [:], mcp: "interrupt_session")
        #expect(result["outcome"] == .string("interrupt_requested"))
    }

    // MARK: interrupt --with-children (crow#1831)

    struct Family {
        let base: AgentInputRouterTests.Fixture
        let handlers: [String: CommandRouter.Handler]
        let working: Session
        let idle: Session
        let terminal: Session
        let done: Session
        let stranger: Session
        let lineageOnly: Session
        var parent: Session { base.sdk }
        var runtime: FakeAgentRuntime { base.runtime }
    }

    static func family() -> Family {
        let base = AgentInputRouterTests.fixture()
        let handlers = makeEngineAgentInputHandlers(
            inputRouter: base.router, mcpRateLimiter: MCPRateLimiter())
        let parent = base.sdk.id
        // `spawn-child` children store notifyParent, true or false.
        let working = Session(name: "working", agentRuntime: .sdk, parentSessionID: parent, notifyParent: true)
        let idle = Session(name: "resting", agentRuntime: .sdk, parentSessionID: parent, notifyParent: false)
        let terminal = Session(name: "in-a-terminal", agentRuntime: .terminal, parentSessionID: parent, notifyParent: true)
        let done = Session(name: "done", status: .completed, agentRuntime: .sdk, parentSessionID: parent, notifyParent: true)
        let stranger = Session(name: "stranger", agentRuntime: .sdk)
        // Only recorded its parent: not a spawn-child child.
        let lineageOnly = Session(name: "started-by-start-work", agentRuntime: .sdk, parentSessionID: parent)
        base.appState.sessions += [working, idle, terminal, done, stranger, lineageOnly]
        base.runtime.attach(parent, turn: "running")
        base.runtime.attach(working.id, turn: "running")
        base.runtime.attach(idle.id, turn: "idle")
        base.runtime.attach(done.id, turn: "running")
        base.runtime.attach(stranger.id, turn: "running")
        base.runtime.attach(lineageOnly.id, turn: "running")
        return Family(base: base, handlers: handlers, working: working, idle: idle, terminal: terminal, done: done,
                      stranger: stranger, lineageOnly: lineageOnly)
    }

    @Test("interrupt --with-children stops the parent and each live spawn-child child whose turn runs, and says so per child")
    func interruptWithChildren() async throws {
        let f = Self.family()
        let result = try await f.handlers["interrupt"]!([
            "session_id": .string(f.parent.id.uuidString), "with_children": .bool(true),
        ])
        #expect(result["outcome"] == .string("interrupt_requested"))
        #expect(Set(f.runtime.interrupts) == [f.parent.id, f.working.id],
                "nobody else's turn, no finished child's, and no session that only records the parent")
        let rows = try #require(result["children"]?.arrayValue).compactMap(\.objectValue)
        func outcome(_ s: Session) -> String? {
            rows.first { $0["session_id"]?.stringValue == s.id.uuidString }?["outcome"]?.stringValue
        }
        #expect(rows.count == 3, "the live children: \(rows)")
        #expect(outcome(f.working) == "interrupt_requested")
        #expect(outcome(f.idle) == "idle")
        #expect(outcome(f.terminal) == "skipped")
        #expect(outcome(f.done) == nil)
        #expect(outcome(f.stranger) == nil)
        #expect(outcome(f.lineageOnly) == nil)
    }

    @Test("Stop all: the parent's Stop sent again under its id stops the children, not the parent's newer turn")
    func stopAllRepeatsTheParentsStop() async throws {
        let f = Self.family()
        let stopID = "6f1d3c2a-9b8e-4c7d-a6f5-e4d3c2b1a098"
        _ = try await f.handlers["interrupt"]!([
            "session_id": .string(f.parent.id.uuidString), "command_id": .string(stopID),
        ])
        f.runtime.attach(f.parent.id, turn: "running")  // a turn someone started while the prompt was open
        f.base.appState.agentStoppedAt[f.parent.id] = nil  // their message ended the Stop
        let result = try await f.handlers["interrupt"]!([
            "session_id": .string(f.parent.id.uuidString), "command_id": .string(stopID), "with_children": .bool(true),
        ])
        #expect(result["outcome"] == .string("interrupt_requested"))
        #expect(f.runtime.interrupts == [f.parent.id, f.working.id], "the parent once, then its working child")
        #expect(f.base.appState.agentStoppedAt[f.parent.id] == nil)
    }

    @Test("Without --with-children, interrupt stops the parent alone")
    func interruptParentOnly() async throws {
        let f = Self.family()
        let result = try await f.handlers["interrupt"]!(["session_id": .string(f.parent.id.uuidString)])
        #expect(result["children"] == nil)
        #expect(f.runtime.interrupts == [f.parent.id])
    }

    @Test("interrupt --with-children is refused for a non-boolean, and over MCP")
    func interruptWithChildrenRefused() async throws {
        let f = Self.family()
        do {
            _ = try await f.handlers["interrupt"]!([
                "session_id": .string(f.parent.id.uuidString), "with_children": .string("yes"),
            ])
            Issue.record("expected a refusal")
        } catch {
            #expect(error.localizedDescription.contains("with_children must be true or false"))
        }
        var mcp: [String: JSONValue] = [
            "session_id": .string(f.parent.id.uuidString), "with_children": .bool(true),
        ]
        mcp[MCPWriteOrigin.paramKey] = MCPWriteOrigin(caller: Self.caller, tool: "interrupt_session").json
        do {
            _ = try await f.handlers["interrupt"]!(mcp)
            Issue.record("expected a refusal")
        } catch {
            #expect(error.localizedDescription.contains("stays with the operator"))
        }
        #expect(f.runtime.interrupts.isEmpty, "a refused stop stops nothing, the parent included")
    }

    // MARK: stop-agent-task (crow#1697)

    private static func task(_ id: String, _ status: AgentTaskStatus = .running, kind: AgentTaskKind = .shell) -> AgentRuntimeTask {
        AgentRuntimeTask(
            taskID: id, kind: kind, status: status, description: "sleep", startedAt: "2026-12-10T19:00:00.000Z",
            endedAt: status.isLive ? nil : "2026-12-10T19:01:00.000Z", isBackgrounded: true)
    }

    @Test("stop-agent-task stops a running task and answers with its outcome; the turn is left alone")
    func stopOneTask() async throws {
        let f = Self.fixture()
        f.requests.setTasks(f.sdk.id, [Self.task("b1"), Self.task("a1", kind: .subagent)])
        f.runtime.attach(f.sdk.id, turn: "running")
        let result = try await call(f, "stop-agent-task", ["task_id": .string("b1")])
        #expect(result == [
            "session_id": .string(f.sdk.id.uuidString), "task_id": .string("b1"),
            "stopped": .bool(true), "status": .string("stopped"),
        ])
        #expect(f.runtime.taskStops.map(\.taskID) == ["b1"])
        #expect(f.runtime.interrupts.isEmpty)
        #expect(f.runtime.forceStops.isEmpty)

        // Not stopped: the runner's reason comes back as it said it.
        f.runtime.taskStopOutcomes = [AgentTaskStopOutcome(taskID: "a1", stopped: false, reason: "timeout")]
        let timedOut = try await call(f, "stop-agent-task", ["task_id": .string("a1")])
        #expect(timedOut["stopped"] == .bool(false))
        #expect(timedOut["reason"] == .string("timeout"))
    }

    @Test("stop-agent-task refuses a task the session doesn't run, an ended one, bad params, and a terminal session")
    func stopTaskRefusals() async throws {
        let f = Self.fixture()
        f.requests.setTasks(f.sdk.id, [Self.task("b1", .completed), Self.task("m1")])
        f.runtime.attach(f.sdk.id, turn: "idle")
        await expectError(f, "stop-agent-task", ["task_id": .string("bzzzzzzzz")], containing: "has no task bzzzzzzzz")
        await expectError(f, "stop-agent-task", ["task_id": .string("b1")],
                          containing: "Task b1 isn't running: it ended (completed)")
        await expectError(f, "stop-agent-task", [:], containing: "give task_id (one task) or all: true (every running task)")
        await expectError(f, "stop-agent-task", ["task_id": .string("m1"), "all": .bool(true)],
                          containing: "give task_id or all: true, not both")
        await expectError(f, "stop-agent-task", ["all": .string("yes")], containing: "all must be true or false")
        await expectError(f, "stop-agent-task", ["session_id": .string(f.base.term.id.uuidString), "all": .bool(true)],
                          containing: "runs its agent in a terminal")
        // The store says it runs, but no runner is attached to stop it.
        f.runtime.detach(f.sdk.id)
        await expectError(f, "stop-agent-task", ["task_id": .string("m1")], containing: "isn't attached")
        // The runtime didn't take it.
        f.runtime.attach(f.sdk.id)
        f.runtime.taskStopError = AgentRuntimeError.unavailable("The SDK runtime didn't answer in 30 seconds.")
        await expectError(f, "stop-agent-task", ["task_id": .string("m1")], containing: "didn't take the task stop")
        #expect(f.runtime.taskStops.map(\.taskID) == ["m1"])
    }

    @Test("stop-agent-task with all stops every task through the runner; with no runner there is nothing to stop")
    func stopAllTasks() async throws {
        let f = Self.fixture()
        var result = try await call(f, "stop-agent-task", ["all": .bool(true)])
        #expect(result == [
            "session_id": .string(f.sdk.id.uuidString), "all": .bool(true), "stopped": .bool(true), "tasks": .array([]),
        ])
        #expect(f.runtime.taskStops.isEmpty, "no runner: its tasks ended with it")

        f.runtime.attach(f.sdk.id, turn: "running")
        f.runtime.taskStopOutcomes = [
            AgentTaskStopOutcome(taskID: "b1", stopped: true, status: "stopped"),
            AgentTaskStopOutcome(taskID: "b2", stopped: false, status: "completed", reason: "not_running"),
        ]
        result = try await call(f, "stop-agent-task", ["all": .bool(true)])
        #expect(result["stopped"] == .bool(false))
        #expect(result["tasks"] == .array([
            .object(["task_id": .string("b1"), "stopped": .bool(true), "status": .string("stopped")]),
            .object(["task_id": .string("b2"), "stopped": .bool(false), "status": .string("completed"),
                     "reason": .string("not_running")]),
        ]))
        #expect(f.runtime.taskStops.map(\.taskID) == [nil])
    }

    @Test("stop-agent-task: a repeat of a command id gets the first answer and stops nothing more")
    func stopTaskCommandIDOnce() async throws {
        let f = Self.fixture()
        f.requests.setTasks(f.sdk.id, [Self.task("b1")])
        f.runtime.attach(f.sdk.id)
        let params: [String: JSONValue] = [
            "task_id": .string("b1"), "command_id": .string("0A1B2C3D-0000-4000-8000-0000000000DD"),
        ]
        let first = try await call(f, "stop-agent-task", params)
        // The store now has it ended; the repeat still gets the first answer.
        f.requests.setTasks(f.sdk.id, [Self.task("b1", .stopped)])
        #expect(try await call(f, "stop-agent-task", params) == first)
        #expect(f.runtime.taskStops.map(\.commandID) == ["0a1b2c3d-0000-4000-8000-0000000000dd"])
    }

    // MARK: answer-question

    private static let twoAnswers: JSONValue = .array([
        .object(["selected": .array([.int(1)])]),
        .object(["selected": .array([.int(0), .int(2)]), "other": .string("XL")]),
    ])

    @Test("answer-question sends an SDK question's answers as data, keyed by question id")
    func answerAsData() async throws {
        let f = Self.fixture()
        let q = RuntimeFixtures.question()
        f.requests.set(f.sdk.id, [q])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [q.requestID])
        let result = try await call(f, "answer-question", ["answers": Self.twoAnswers])
        #expect(result == ["delivered": .string("runtime"), "request_id": .string(q.requestID)])
        #expect(f.runtime.responded == [FakeAgentRuntime.Responded(
            session: f.sdk.id, requestID: q.requestID,
            response: AgentRuntimeResponse(decision: .accept, answers: ["q1": ["Dog"], "q2": ["S", "L", "XL"]]))])
        #expect(f.base.pane.typed.isEmpty, "no keys pressed")
    }

    @Test("answer-question: a repeat of a command id is a no-op that returns the first answer")
    func answerCommandIDOnce() async throws {
        let f = Self.fixture()
        let q = RuntimeFixtures.question()
        f.requests.set(f.sdk.id, [q])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [q.requestID])
        let params: [String: JSONValue] = [
            "answers": Self.twoAnswers, "command_id": .string("0a1b2c3d-0000-4000-8000-0000000000cc"),
        ]
        let first = try await call(f, "answer-question", params)
        #expect(try await call(f, "answer-question", params) == first)
        #expect(f.runtime.responded.count == 1)
        #expect(f.runtime.respondCommandIDs == ["0a1b2c3d-0000-4000-8000-0000000000cc"])
    }

    @Test("answer-question accepts tool_id (the request's tool call) or request_id")
    func answerByID() async throws {
        let f = Self.fixture()
        let q = RuntimeFixtures.question()
        f.requests.set(f.sdk.id, [q])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [q.requestID])
        _ = try await call(f, "answer-question", ["tool_id": .string("toolu_pet"), "answers": Self.twoAnswers])
        _ = try await call(f, "answer-question", ["request_id": .string(q.requestID), "answers": Self.twoAnswers])
        #expect(f.runtime.responded.count == 2)
        await expectError(f, "answer-question", [
            "tool_id": .string("toolu_pet"), "request_id": .string(q.requestID), "answers": Self.twoAnswers,
        ], containing: "not both")
    }

    @Test("answer-question refuses bad answers, an approval, none open, a question no longer live")
    func answerRefusals() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        await expectError(f, "answer-question", ["answers": Self.twoAnswers], containing: "no open question")

        let q = RuntimeFixtures.question()
        let approval = RuntimeFixtures.approval()
        f.requests.set(f.sdk.id, [approval, q])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [approval.requestID, q.requestID])
        await expectError(f, "answer-question", ["answers": .array([.object(["selected": .array([.int(0)])])])],
                          containing: "Expected 2 answers")
        await expectError(f, "answer-question", ["answers": .array([
            .object(["selected": .array([.int(5)])]), .object(["selected": .array([.int(0)])]),
        ])], containing: "no such option")
        await expectError(f, "answer-question", ["answers": .array([
            .object(["selected": .array([.int(0), .int(1)])]), .object(["selected": .array([.int(0)])]),
        ])], containing: "exactly one answer")
        await expectError(f, "answer-question", ["request_id": .string(approval.requestID), "answers": Self.twoAnswers],
                          containing: "crow approve")

        f.runtime.attach(f.sdk.id, turn: "running", pending: [approval.requestID])
        await expectError(f, "answer-question", ["answers": Self.twoAnswers], containing: "crow send")
        let recovered = RuntimeFixtures.question("request:claude:toolu_old", capability: .message)
        f.requests.set(f.sdk.id, [recovered])
        await expectError(f, "answer-question", ["answers": Self.twoAnswers], containing: "crow send")
        #expect(f.runtime.responded.isEmpty)
    }

    @Test("answer_question over MCP marks the free text, and refuses a detached runner")
    func answerOverMCP() async throws {
        let f = Self.fixture()
        let q = RuntimeFixtures.question()
        f.requests.set(f.sdk.id, [q])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [q.requestID])
        _ = try await call(f, "answer-question", ["answers": Self.twoAnswers], mcp: "answer_question")
        #expect(f.runtime.responded.first?.response.answers?["q2"] == ["S", "L", "[via MCP: Claude 1a2b3c4d] XL"])
        f.runtime.detach(f.sdk.id)
        await expectError(f, "answer-question", ["answers": Self.twoAnswers], mcp: "answer_question",
                          containing: "runner isn't attached")
    }

    @Test("With no event store, SDK questions and approvals are refused with the reason")
    func noRequestStore() async {
        let base = AgentInputRouterTests.fixture()
        let router = AgentInputRouter(appState: base.appState, runtime: base.runtime, requests: nil)
        let handlers = makeEngineAgentInputHandlers(inputRouter: router, mcpRateLimiter: MCPRateLimiter())
        base.runtime.attach(base.sdk.id)
        do {
            _ = try await handlers["approve"]!([
                "session_id": .string(base.sdk.id.uuidString), "decision": .string("accept"),
            ])
            Issue.record("expected a refusal")
        } catch {
            #expect(error.localizedDescription.contains("event store"))
        }
    }
}

/// Counts runs across tasks.
private actor Counter {
    private(set) var value = 0
    func next() -> Int {
        value += 1
        return value
    }
}
