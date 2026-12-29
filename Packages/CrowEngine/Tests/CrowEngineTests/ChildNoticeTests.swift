import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// crow#1831: a child's run ending, its PR merging or closing, or its question
/// or approval reaches its parent as one coalesced child notice, through the
/// parent's input route. No runner and no tmux: the runtime and the pane are
/// fakes, and the clock is a test's.
@Suite("Child notices (crow#1831)")
@MainActor
struct ChildNoticeTests {
    final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(minutes: Double) { now = now.addingTimeInterval(minutes * 60) }
    }

    final class Pane: @unchecked Sendable {
        var typed: [(UUID, String)] = []
        var canSend = true
        var command: String? = "claude"
        /// How many times the pane's command was read (a tmux call in crowd).
        var reads = 0
    }

    struct Fixture {
        let appState: AppState
        let runtime: FakeAgentRuntime
        let pane: Pane
        let clock: Clock
        let controller: ChildNoticeController
        let parent: Session
        let child: Session
        let logs: Logs
        let requests: FakeRequestSource?
        @MainActor var router: AgentInputRouter { controller.router }
    }

    final class Logs: @unchecked Sendable {
        var lines: [String] = []
        var notices: [String] { lines.filter { $0.hasPrefix("[ChildNotice] parent=") } }
        var drops: [String] { lines.filter { $0.contains("dropped the notice") } }
    }

    static func child(_ name: String, parent: UUID, notify: Bool? = true) -> Session {
        Session(name: name, kind: .work, agentKind: .claudeCode, agentRuntime: .sdk,
                parentSessionID: parent, notifyParent: notify)
    }

    /// The event store as crowd's router reads it.
    struct StoreRequests: AgentRuntimeRequestSource {
        let store: AgentEventStore
        func pendingRequests(session: UUID) async throws -> [AgentRuntimeRequest] {
            try await store.pendingRequests(session: session)
        }
        func tasks(session: UUID, includeEnded: Bool) async throws -> [AgentRuntimeTask] { [] }
    }

    static func fixture(
        parentRuntime: AgentRuntime = .sdk, requests: Bool = false, store: AgentEventStore? = nil
    ) -> Fixture {
        let appState = AppState()
        let parent = Session(name: "parent", kind: .work, agentKind: .claudeCode, agentRuntime: parentRuntime)
        let child = Self.child("api-retry-backoff", parent: parent.id)
        appState.sessions = [parent, child]
        if parentRuntime == .terminal {
            appState.terminals[parent.id] = [
                SessionTerminal(sessionID: parent.id, name: "Claude Code", cwd: "/work", isManaged: true),
            ]
        }
        let pane = Pane()
        let runtime = FakeAgentRuntime()
        runtime.attachOnStart = true
        let clock = Clock()
        let source = requests ? FakeRequestSource() : nil
        let router = AgentInputRouter(
            appState: appState, runtime: runtime, requests: store.map { StoreRequests(store: $0) } ?? source,
            terminal: .init(
                canSend: { _ in pane.canSend },
                deliver: { terminal, text in pane.typed.append((terminal.id, text)) },
                paneCommand: { _ in
                    pane.reads += 1
                    return pane.command
                }),
            now: { clock.now })
        let controller = ChildNoticeController(
            appState: appState, router: router, now: { clock.now })
        let logs = Logs()
        controller.log = { logs.lines.append($0) }
        return Fixture(
            appState: appState, runtime: runtime, pane: pane, clock: clock, controller: controller,
            parent: parent, child: child, logs: logs, requests: source)
    }

    static func event(_ session: UUID, _ body: AgentRuntimeEventBody) -> AgentRuntimeEvent {
        AgentRuntimeEvent(sessionID: session, at: "2027-01-15T08:00:00.000Z", body: body)
    }

    static func turnEnded(
        _ session: UUID, _ status: AgentRunStatus = .completed, imported: Bool? = nil, turn: String? = nil
    ) -> AgentRuntimeEvent {
        event(session, .turnCompleted(AgentRuntimeTurnCompleted(
            turnID: turn ?? "t-\(UUID().uuidString.prefix(6))", status: status,
            usage: AgentRuntimeTurnUsage(totalInputTokens: 10, outputTokens: 5), durationMs: 1_000,
            imported: imported)))
    }

    static func turnStarted(_ session: UUID, imported: Bool? = nil, turn: String? = nil) -> AgentRuntimeEvent {
        event(session, .turnStarted(AgentRuntimeTurnStarted(
            turnID: turn ?? "t-\(UUID().uuidString.prefix(6))", status: imported == true ? .completed : .running,
            imported: imported)))
    }

    static func request(
        _ id: String, kind: AgentRequestKind = .command, status: AgentRequestStatus = .pending, tool: String? = "Bash",
        capability: AgentRequestResponseCapability = .live(supportsFeedback: true)
    ) -> AgentRuntimeRequest {
        AgentRuntimeRequest(
            requestID: id, turnID: "t1", kind: kind, status: status,
            responseCapability: capability, createdAt: "2027-01-15T08:00:00Z", toolName: tool)
    }

    static func requestOpened(
        _ session: UUID, id: String, kind: AgentRequestKind = .command, status: AgentRequestStatus = .pending,
        tool: String? = "Bash", capability: AgentRequestResponseCapability = .live(supportsFeedback: true)
    ) -> AgentRuntimeEvent {
        event(session, .requestOpened(request(id, kind: kind, status: status, tool: tool, capability: capability)))
    }

    static func requestResolved(_ session: UUID, id: String, kind: AgentRequestKind = .command) -> AgentRuntimeEvent {
        event(session, .requestResolved(request(id, kind: kind, status: .resolved)))
    }

    // MARK: - Rules

    @Test("A child's line names it, says its news in order, and says how to read more")
    func lineText() {
        let id = UUID()
        var news = ChildNews(childID: id, childName: "api-retry-backoff", since: .now)
        news.add(.init(event: .prMerged, detail: "12"), childName: "api-retry-backoff")
        #expect(ChildNotice.line(news)
            == "[crow] Child `api-retry-backoff` (\(id.uuidString)): PR #12 merged. "
            + "`crow get-session --session \(id.uuidString)`")
        news.add(.init(event: .runEnded), childName: "api-retry-backoff")
        news.add(.init(event: .approval, detail: "Bash"), childName: "renamed `x`\nline")
        news.add(.init(event: .runEnded), childName: "renamed `x`\nline")
        #expect(news.events == [.prMerged, .approval, .runEnded], "a kind seen again moves to the end, once")
        let line = ChildNotice.line(news)
        #expect(line.contains("`renamed  x  line`"), "no backtick or newline breaks the quote: \(line)")
        #expect(line.contains("PR #12 merged, then waits on an approval from the operator (Bash), then run ended."))
    }

    @Test("What a child's runtime events say: runs that complete or fail, and pending requests")
    func eventsFromRuntime() {
        let id = UUID()
        let said = ChildNotice.events(from: [
            Self.turnEnded(id),
            Self.turnEnded(id, .failed),
            Self.turnEnded(id, .interrupted),
            Self.turnEnded(id, .cancelled),
            Self.turnEnded(id, imported: true),
            Self.requestOpened(id, id: "q1", kind: .userInput, tool: "AskUserQuestion"),
            Self.requestOpened(id, id: "a1"),
            Self.requestOpened(id, id: "a2", status: .resolved),
            Self.requestResolved(id, id: "q1"),
        ], requestOpen: false)
        #expect(said.map(\.event) == [.runEnded, .runFailed, .question, .approval])
        #expect(said.map { $0.requests.map(\.id) } == [[], [], ["q1"], ["a1"]])
        #expect(said.last?.requests.first?.detail == "Bash")
        #expect(ChildNotice.closedRequests(from: [Self.requestResolved(id, id: "q1"), Self.turnEnded(id)]) == ["q1"])

        let withRequest = ChildNotice.events(from: [Self.turnEnded(id)], requestOpen: true)
        #expect(withRequest.isEmpty, "a run that ends with a request open says nothing; the request does")
    }

    @Test("The log line: parent, children and event kinds, each once")
    func logLine() {
        let parent = UUID()
        let a = ChildNews(childID: UUID(), childName: "a", entries: [.init(event: .runEnded), .init(event: .question)],
                          since: .now)
        let b = ChildNews(childID: UUID(), childName: "b", entries: [.init(event: .runEnded)], since: .now)
        #expect(ChildNotice.logLine(parent: parent, news: [a, b])
            == "[ChildNotice] parent=\(parent.uuidString) children=\(a.childID.uuidString),\(b.childID.uuidString) "
            + "events=run_ended,question")
    }

    @Test("A question or an approval stands for every request of its kind still open")
    func severalRequestsOneEntry() {
        let id = UUID()
        var news = ChildNews(childID: id, childName: "c", since: .now)
        news.add(.init(event: .approval, detail: "Bash", requestID: "a1"), childName: "c")
        news.add(.init(event: .runEnded), childName: "c")
        news.add(.init(event: .approval, detail: "Edit", requestID: "a2"), childName: "c")
        news.add(.init(event: .approval, detail: "Bash", requestID: "a1"), childName: "c")
        #expect(news.events == [.runEnded, .approval])
        #expect(news.entries.last?.requests.map(\.id) == ["a2", "a1"], "one entry, each request once, newest last")
        #expect(ChildNotice.line(news).contains("run ended, then waits on 2 approvals from the operator (Edit, Bash)."))

        let tookA1 = news.dropRequests { $0 == "a1" }
        #expect(tookA1)
        #expect(ChildNotice.line(news).contains("run ended, then waits on an approval from the operator (Edit)."),
                "the other request still open: the child still waits")
        let tookA1Again = news.dropRequests { $0 == "a1" }
        #expect(!tookA1Again, "nothing left to take")
        let tookA2 = news.dropRequests { $0 == "a2" }
        #expect(tookA2)
        #expect(news.events == [.runEnded], "none left open: the entry goes")

        news.add(.init(event: .question, requestID: "q1"), childName: "c")
        news.add(.init(event: .question, requestID: "q2"), childName: "c")
        #expect(ChildNotice.line(news).contains("waits on 2 questions for the operator"))
        let tookRunEnd = news.dropRunEnds()
        #expect(tookRunEnd)
        #expect(news.events == [.question])
    }

    @Test("A batch leaves the child working when its last live turn started and hasn't ended")
    func leavesTurnRunning() {
        let id = UUID()
        #expect(ChildNotice.leavesTurnRunning([Self.turnEnded(id), Self.turnStarted(id)]))
        #expect(!ChildNotice.leavesTurnRunning([Self.turnStarted(id), Self.turnEnded(id)]))
        #expect(!ChildNotice.leavesTurnRunning([Self.turnStarted(id, imported: true)]), "read back from the transcript")
        #expect(ChildNotice.leavesTurnRunning([Self.turnStarted(id), Self.turnEnded(id, imported: true)]))
        #expect(!ChildNotice.leavesTurnRunning([Self.requestOpened(id, id: "a1")]))
    }

    // MARK: - Coalescing

    @Test("Three events from one child before the parent takes the notice become one line")
    func threeEventsOneLine() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id, turn: "running")
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id)], requestOpen: false)
        f.controller.noteRuntimeEvents(
            childID: f.child.id, events: [Self.requestOpened(f.child.id, id: "q1", kind: .userInput)],
            requestOpen: true)
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty, "the parent's turn is running: it gets the notice after it")

        f.runtime.attach(f.parent.id, turn: "idle")
        await f.controller.deliverWaiting()
        let sent = try #require(f.runtime.sent.first)
        #expect(f.runtime.sent.count == 1)
        #expect(sent.session == f.parent.id)
        #expect(sent.mode == .queue)
        let lines = sent.text.split(separator: "\n")
        #expect(lines.count == 1)
        #expect(sent.text == "[crow] Child `api-retry-backoff` (\(f.child.id.uuidString)): run ended, then waits on "
            + "a question for the operator, then PR #12 merged. `crow get-session --session \(f.child.id.uuidString)`")
        #expect(f.logs.notices == [
            "[ChildNotice] parent=\(f.parent.id.uuidString) children=\(f.child.id.uuidString) "
                + "events=run_ended,question,pr_merged",
        ])
        #expect(f.controller.waiting.isEmpty)
    }

    @Test("Two children's news goes in one notice, one line each, oldest first")
    func twoChildrenOneNotice() async throws {
        let f = Self.fixture()
        let other = Self.child("infra-terraform", parent: f.parent.id)
        f.appState.sessions.append(other)
        f.runtime.attach(f.parent.id)
        f.controller.notePRFinished(childID: other.id, merged: false, prNumber: 3)
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id, .failed)], requestOpen: false)
        await f.controller.deliverWaiting()
        let lines = try #require(f.runtime.sent.first).text.split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(lines[0].contains("`infra-terraform`") && lines[0].contains("PR #3 closed without merging"))
        #expect(lines[1].contains("`api-retry-backoff`") && lines[1].contains("run failed"))
        #expect(f.logs.notices.count == 1)
    }

    @Test("One child adds at most one line per 10 minutes; its later news waits, then goes")
    func tenMinuteCap() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id)
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id)], requestOpen: false)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.count == 1)

        f.clock.advance(minutes: 3)
        f.controller.noteRuntimeEvents(
            childID: f.child.id, events: [Self.requestOpened(f.child.id, id: "a1")], requestOpen: true)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.count == 1, "3 minutes after its last line, the child's news waits")
        #expect(f.controller.waiting[f.parent.id]?.map(\.childID) == [f.child.id])

        // Another child isn't held by this one's cap.
        let other = Self.child("other", parent: f.parent.id)
        f.appState.sessions.append(other)
        f.controller.notePRFinished(childID: other.id, merged: true, prNumber: 4)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.count == 2)
        #expect(f.runtime.sent[1].text.contains("`other`"))
        #expect(!f.runtime.sent[1].text.contains("`api-retry-backoff`"))

        f.clock.advance(minutes: 6.9)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.count == 2, "still inside the 10 minutes")
        f.clock.advance(minutes: 0.2)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.count == 3)
        #expect(f.runtime.sent[2].text.contains("`api-retry-backoff`"))
        #expect(f.runtime.sent[2].text.contains("waits on an approval from the operator (Bash)"))
    }

    @Test("The cap is the configured minutes")
    func configuredCap() async throws {
        let f = Self.fixture()
        f.controller.intervalMinutes = { 2 }
        f.runtime.attach(f.parent.id)
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id)], requestOpen: false)
        await f.controller.deliverWaiting()
        f.clock.advance(minutes: 1)
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id)], requestOpen: false)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.count == 1)
        f.clock.advance(minutes: 1)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.count == 2)
    }

    @Test("A request the runner sends again is news once")
    func requestOnce() async {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id)
        for _ in 0..<2 {
            f.controller.noteRuntimeEvents(
                childID: f.child.id, events: [Self.requestOpened(f.child.id, id: "a1")], requestOpen: true)
            await f.controller.deliverWaiting()
            f.clock.advance(minutes: 11)
        }
        #expect(f.runtime.sent.count == 1)
    }

    // MARK: - Holds and delivery

    @Test("A parent with an open request gets the notice once it is answered")
    func holdBehindOpenRequest() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id, pending: ["req-1"])
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id)], requestOpen: false)
        #expect(f.controller.readiness(parentID: f.parent.id) == .hold("it waits on an approval or a question"))
        await f.controller.deliverWaiting()
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty)
        #expect(f.logs.lines.filter { $0.contains("holding the notice") }.count == 1, "the hold is logged once")
        #expect(f.controller.waiting[f.parent.id]?.count == 1, "the notice still waits")

        // Answered: the agent works on, then its turn ends.
        f.runtime.attach(f.parent.id, turn: "running")
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty)
        f.runtime.attach(f.parent.id)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.count == 1)
        #expect(f.runtime.starts.isEmpty, "the runner was up")
    }

    @Test("A parent whose runner is stopped is resumed by id for the notice", arguments: [false, true])
    func stoppedParentResumed(parked: Bool) async throws {
        let f = Self.fixture()
        if parked, let i = f.appState.sessions.firstIndex(where: { $0.id == f.parent.id }) {
            f.appState.sessions[i].agentParkedAt = f.clock.now
        }
        // No runner at all: a completed parent's retired runner, or a parked one.
        #expect(f.controller.readiness(parentID: f.parent.id) == .ready)
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        await f.controller.deliverWaiting()
        #expect(f.runtime.starts == [f.parent.id], "one start, on the parent's conversation")
        #expect(f.runtime.sent.count == 1)
        #expect(f.runtime.sent.first?.session == f.parent.id)
        #expect(f.logs.notices.count == 1)
    }

    /// crow#2037 review: the crash limit stopped the parent and it stayed on
    /// the SDK (an OpenCode one). Its child's news mustn't run it again.
    @Test("A parent the crash limit stopped gets the notice only once somebody wrote to it",
          arguments: [SessionStatus.active, .completed])
    func crashStoppedParentWaits(status: SessionStatus) async throws {
        let f = Self.fixture()
        let i = try #require(f.appState.sessions.firstIndex { $0.id == f.parent.id })
        f.appState.sessions[i].status = status
        f.appState.sessions[i].agentCrashStoppedAt = f.clock.now
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        await f.controller.deliverWaiting()
        #expect(f.controller.readiness(parentID: f.parent.id)
            == .hold("its runner kept crashing, so it was stopped; the notice waits for its next message"))
        #expect(f.runtime.starts.isEmpty && f.runtime.sent.isEmpty)
        #expect(f.controller.waiting[f.parent.id]?.count == 1, "the notice still waits")

        // A message started it, which clears the mark (`startNow`).
        f.appState.sessions[i].agentCrashStoppedAt = nil
        f.runtime.attach(f.parent.id)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.count == 1 && f.runtime.starts.isEmpty)
    }

    @Test("A completed parent's stopped runner is resumed too, and the parent stays completed")
    func completedParentResumed() async throws {
        let f = Self.fixture()
        if let i = f.appState.sessions.firstIndex(where: { $0.id == f.parent.id }) {
            f.appState.sessions[i].status = .completed
        }
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        await f.controller.deliverWaiting()
        #expect(f.runtime.starts == [f.parent.id])
        #expect(f.runtime.sent.count == 1)
        #expect(f.appState.sessions.first { $0.id == f.parent.id }?.status == .completed)
    }

    @Test("An archived parent gets nothing: the news is dropped and logged")
    func archivedParentGetsNothing() async {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id)
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id)], requestOpen: false)
        if let i = f.appState.sessions.firstIndex(where: { $0.id == f.parent.id }) {
            f.appState.sessions[i].status = .archived
        }
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty)
        #expect(f.runtime.starts.isEmpty)
        #expect(f.controller.waiting.isEmpty)
        #expect(f.logs.drops.count == 1)
        #expect(f.logs.drops.first?.contains("it is archived") == true)
        #expect(f.logs.notices.isEmpty, "a drop never reads as a delivered notice")

        // News after the archive is dropped as it comes.
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 1)
        #expect(f.controller.waiting.isEmpty)
        #expect(f.logs.drops.count == 2)
    }

    @Test("A deleted parent gets nothing either")
    func deletedParentGetsNothing() async {
        let f = Self.fixture()
        f.appState.sessions.removeAll { $0.id == f.parent.id }
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 1)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty)
        #expect(f.logs.drops.first?.contains("no longer exists") == true)
    }

    @Test("A terminal parent gets the notice typed into its managed terminal, unless its agent is at a shell")
    func terminalParent() async throws {
        let f = Self.fixture(parentRuntime: .terminal)
        f.pane.command = "zsh"
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        await f.controller.deliverWaiting()
        #expect(f.pane.typed.isEmpty, "text typed into a shell would run as a command")

        f.pane.command = "claude"
        f.appState.hookState(for: f.parent.id).pendingNotification = HookNotification(
            message: "Permission requested", notificationType: "permission_prompt")
        await f.controller.deliverWaiting()
        #expect(f.pane.typed.isEmpty, "a permission prompt is open")

        f.appState.hookState(for: f.parent.id).pendingNotification = nil
        await f.controller.deliverWaiting()
        let typed = try #require(f.pane.typed.first)
        #expect(f.pane.typed.count == 1)
        #expect(typed.1.hasPrefix("[crow] Child `api-retry-backoff`"))
        #expect(typed.1.hasSuffix("\n"), "the newline submits it")
        #expect(f.runtime.sent.isEmpty)
    }

    @Test("A refused delivery waits again, merged with what the child did since, and goes later")
    func refusedRequeues() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id)
        f.runtime.refuseNextSends(1)
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id)], requestOpen: false)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty)
        #expect(f.controller.waiting[f.parent.id]?.first?.events == [.runEnded])
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty, "it backs off before trying again")
        f.clock.advance(minutes: 1)
        await f.controller.deliverWaiting()
        let sent = try #require(f.runtime.sent.first)
        #expect(sent.text.contains("run ended, then PR #12 merged"))
        #expect(f.runtime.attempts.count == 2)
        #expect(f.runtime.attempts[0] != f.runtime.attempts[1], "a refused id isn't reused")
    }

    // MARK: - A Stop sticks (review of #1906)

    @Test("After a Stop, news doesn't start the parent's next turn; its next message ends the hold")
    func stopSticks() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id, turn: "running")
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id)], requestOpen: false)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty, "held behind the running turn")

        let outcome = try await f.router.interrupt(sessionID: f.parent.id, force: false, origin: .operatorSend)
        #expect(outcome == .interruptRequested)
        #expect(f.appState.agentStoppedAt[f.parent.id] == f.clock.now)
        f.runtime.attach(f.parent.id)  // the Stop ended the turn
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty, "an interrupted turn isn't a finished one: the notice waits")
        #expect(f.logs.lines.contains { $0.contains("it was stopped") })

        // News after the Stop (say, after Only this one) waits too.
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        f.clock.advance(minutes: 30)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty)

        // Crow's own prompts don't end it; the operator's next message does.
        _ = try await f.router.deliver(sessionID: f.parent.id, text: "CI failed\n", mode: .queue, origin: .autoRespond)
        #expect(f.appState.agentStoppedAt[f.parent.id] != nil)
        _ = try await f.router.deliver(sessionID: f.parent.id, text: "carry on\n", mode: .steer, origin: .operatorSend)
        #expect(f.appState.agentStoppedAt[f.parent.id] == nil)
        f.runtime.attach(f.parent.id, turn: "running")
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.count == 2, "the message's turn runs: the notice waits for it")
        f.runtime.attach(f.parent.id)
        await f.controller.deliverWaiting()
        let notice = try #require(f.runtime.sent.last)
        #expect(f.runtime.sent.count == 3)
        #expect(notice.text.contains("run ended, then PR #12 merged"))
    }

    @Test("After a Force stop that left no runner, news doesn't start one")
    func forceStopLeavesNoRunner() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id, turn: "running")
        _ = try await f.router.interrupt(sessionID: f.parent.id, force: true, origin: .operatorSend)
        f.runtime.detach(f.parent.id, state: .stopped)
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        await f.controller.deliverWaiting()
        #expect(f.runtime.starts.isEmpty)
        #expect(f.runtime.sent.isEmpty)
        #expect(f.controller.waiting[f.parent.id]?.count == 1, "the news still waits")
        #expect(AgentInputOrigin.operatorSend.endsStop && AgentInputOrigin.session.endsStop && AgentInputOrigin.mcp.endsStop)
        #expect(!AgentInputOrigin.childNotice.endsStop && !AgentInputOrigin.autoRespond.endsStop)
    }

    @Test("The Stop holds notices while the runtime takes it, and a stop it refused gives the hold back")
    func stopMarkedFirst() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id, turn: "running")
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        final class Seen: @unchecked Sendable { var readiness: ChildNoticeController.Readiness? }
        let seen = Seen()
        let (runtime, controller, parent) = (f.runtime, f.controller, f.parent.id)
        f.runtime.onInterrupt = { _ in
            // The turn ends before the runtime answers, and a pass runs.
            runtime.attach(parent)
            await MainActor.run { seen.readiness = controller.readiness(parentID: parent) }
            await controller.deliverWaiting()
        }
        _ = try await f.router.interrupt(sessionID: f.parent.id, force: false, origin: .operatorSend)
        #expect(seen.readiness == .hold("it was stopped; the notice waits for its next message"))
        #expect(f.runtime.sent.isEmpty)

        // Refused: no Stop happened, so it holds nothing.
        let g = Self.fixture()
        g.runtime.attach(g.parent.id, turn: "running")
        g.runtime.interruptError = AgentRuntimeError.runnerFailed("gone")
        await #expect(throws: AgentInputError.self) {
            _ = try await g.router.interrupt(sessionID: g.parent.id, force: false, origin: .operatorSend)
        }
        #expect(g.appState.agentStoppedAt[g.parent.id] == nil)
        await #expect(throws: AgentInputError.self) {
            _ = try await g.router.interrupt(sessionID: g.parent.id, force: true, origin: .operatorSend)
        }
        #expect(g.appState.agentStoppedAt[g.parent.id] == nil)
    }

    // MARK: - Answered requests (review of #1906)

    @Test("A question answered before the parent takes the notice isn't announced")
    func answeredQuestionDropped() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id, turn: "running")
        f.controller.noteRuntimeEvents(
            childID: f.child.id, events: [Self.requestOpened(f.child.id, id: "q1", kind: .userInput)], requestOpen: true)
        #expect(f.controller.waiting[f.parent.id]?.first?.events == [.question])
        f.controller.noteRuntimeEvents(
            childID: f.child.id, events: [Self.requestResolved(f.child.id, id: "q1", kind: .userInput)],
            requestOpen: false)
        #expect(f.controller.waiting.isEmpty, "nothing else to say: no notice")

        // Its other news stays, without the answered request.
        f.controller.noteRuntimeEvents(
            childID: f.child.id, events: [Self.requestOpened(f.child.id, id: "a1")], requestOpen: true)
        f.controller.noteRuntimeEvents(
            childID: f.child.id, events: [Self.requestResolved(f.child.id, id: "a1"), Self.turnEnded(f.child.id)],
            requestOpen: false)
        f.runtime.attach(f.parent.id)
        await f.controller.deliverWaiting()
        let sent = try #require(f.runtime.sent.first)
        #expect(sent.text == "[crow] Child `api-retry-backoff` (\(f.child.id.uuidString)): run ended. "
            + "`crow get-session --session \(f.child.id.uuidString)`")
    }

    @Test("A request opened and closed in one batch is no news")
    func openedAndClosedInOneBatch() {
        let f = Self.fixture()
        f.controller.noteRuntimeEvents(
            childID: f.child.id,
            events: [Self.requestOpened(f.child.id, id: "a1"), Self.requestResolved(f.child.id, id: "a1")],
            requestOpen: false)
        #expect(f.controller.waiting.isEmpty)
    }

    @Test("At delivery, a request the child's store no longer has open is left out")
    func storeCheckedAtDelivery() async throws {
        let f = Self.fixture(requests: true)
        let store = try #require(f.requests)
        f.runtime.attach(f.parent.id)
        // Its close never reached the controller: the store still says so.
        f.controller.noteRuntimeEvents(
            childID: f.child.id, events: [Self.requestOpened(f.child.id, id: "q1", kind: .userInput)], requestOpen: true)
        store.set(f.child.id, [])
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty, "nothing else to say: nothing sent, and no runner started")
        #expect(f.controller.waiting.isEmpty)
        #expect(f.controller.sending.isEmpty)

        // One still open is announced; one closed beside other news is left out.
        f.controller.noteRuntimeEvents(
            childID: f.child.id, events: [Self.requestOpened(f.child.id, id: "a1")], requestOpen: true)
        store.set(f.child.id, [Self.request("a1")])
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.last?.text.contains("waits on an approval from the operator (Bash)") == true)

        f.clock.advance(minutes: 11)
        f.controller.noteRuntimeEvents(
            childID: f.child.id, events: [Self.requestOpened(f.child.id, id: "a2")], requestOpen: true)
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        store.set(f.child.id, [])
        await f.controller.deliverWaiting()
        let last = try #require(f.runtime.sent.last)
        #expect(f.runtime.sent.count == 2)
        #expect(last.text.contains(": PR #12 merged."))
        #expect(!last.text.contains("approval"))
    }

    @Test("Answering the newer of two open requests of one kind still announces the older",
          arguments: [AgentRequestKind.command, .userInput])
    func olderRequestStillAnnounced(kind: AgentRequestKind) async throws {
        let f = Self.fixture(requests: true)
        let store = try #require(f.requests)
        f.runtime.attach(f.parent.id, turn: "running")
        let tools: (String, String) = kind == .userInput ? ("AskUserQuestion", "AskUserQuestion") : ("Bash", "Edit")
        f.controller.noteRuntimeEvents(
            childID: f.child.id, events: [Self.requestOpened(f.child.id, id: "r1", kind: kind, tool: tools.0)],
            requestOpen: true)
        f.controller.noteRuntimeEvents(
            childID: f.child.id, events: [Self.requestOpened(f.child.id, id: "r2", kind: kind, tool: tools.1)],
            requestOpen: true)
        f.controller.noteRuntimeEvents(
            childID: f.child.id, events: [Self.requestResolved(f.child.id, id: "r2", kind: kind)], requestOpen: true)
        store.set(f.child.id, [Self.request("r1", kind: kind, tool: tools.0)])
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty, "the parent's turn is running")

        f.runtime.attach(f.parent.id)
        await f.controller.deliverWaiting()
        let sent = try #require(f.runtime.sent.first)
        let waits = kind == .userInput
            ? "waits on a question for the operator." : "waits on an approval from the operator (Bash)."
        #expect(sent.text.contains(": \(waits) `crow get-session"), "\(sent.text)")
    }

    @Test("At delivery, a request of two still open keeps the line; both open, the line counts them")
    func twoOpenRequestsAtDelivery() async throws {
        let f = Self.fixture(requests: true)
        let store = try #require(f.requests)
        f.runtime.attach(f.parent.id)
        f.controller.noteRuntimeEvents(
            childID: f.child.id,
            events: [Self.requestOpened(f.child.id, id: "a1"), Self.requestOpened(f.child.id, id: "a2", tool: "Edit")],
            requestOpen: true)
        store.set(f.child.id, [Self.request("a1"), Self.request("a2", tool: "Edit")])
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.last?.text.contains("waits on 2 approvals from the operator (Bash, Edit).") == true)

        // Two more; the store has only the older one open when the line goes.
        f.clock.advance(minutes: 11)
        f.controller.noteRuntimeEvents(
            childID: f.child.id,
            events: [Self.requestOpened(f.child.id, id: "a3"), Self.requestOpened(f.child.id, id: "a4", tool: "Edit")],
            requestOpen: true)
        store.set(f.child.id, [Self.request("a3")])
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.count == 2)
        #expect(f.runtime.sent.last?.text.contains(": waits on an approval from the operator (Bash).") == true)
    }

    // MARK: - A question its runner left answerable by message (review of #1906)

    @Test("A question a dead runner left answerable by message neither makes news nor silences the child's runs")
    func messageOnlyQuestionThroughTheStore() async throws {
        let events = try AgentEventStore.inMemory()
        let f = Self.fixture(store: events)
        f.runtime.attach(f.parent.id, turn: "running")
        let follower = Task.detached { [controller = f.controller] in
            await ChildNoticeController.follow(events, controller: controller)
        }
        // The follower subscribes when it first runs: a probe child's batch
        // that lands says it has.
        let probe = Self.child("probe", parent: f.parent.id)
        f.appState.sessions.append(probe)
        for attempt in 1...100 where f.controller.waiting.isEmpty {
            try await events.append(session: probe.id, events: [AgentEventInput(
                eventID: "p\(attempt)", event: Self.turnEnded(probe.id))])
            try await Task.sleep(for: .milliseconds(20))
        }
        let child = f.child.id
        func news() -> [ChildNoticeEvent]? {
            f.controller.waiting[f.parent.id]?.first { $0.childID == child }?.events
        }
        func batch(_ name: String, _ list: [AgentRuntimeEvent]) async throws {
            try await events.append(session: child, events: list.enumerated().map {
                AgentEventInput(eventID: "\(name)-\($0.offset)", event: $0.element)
            })
        }
        func settle(until expected: [ChildNoticeEvent]?) async throws {
            for _ in 0..<100 where news() != expected { try await Task.sleep(for: .milliseconds(10)) }
        }

        try await batch("start", [Self.turnStarted(child, turn: "t1")])
        try await batch("ask", [Self.requestOpened(child, id: "q1", kind: .userInput, tool: "AskUserQuestion")])
        try await settle(until: [.question])
        #expect(news() == [.question])

        // The runner dies: recovery fails the cut turn and leaves the
        // question answerable by message.
        try await batch("cut", [
            Self.turnEnded(child, .failed, turn: "t1"),
            Self.requestOpened(child, id: "q1", kind: .userInput, tool: "AskUserQuestion", capability: .message),
        ])
        try await settle(until: [.runFailed])
        #expect(news() == [.runFailed], "the run failed; its store can't tell when the question is answered")

        // The operator answers with an ordinary message: the question stays
        // pending in the store, and the child's run that follows is news.
        try await batch("answer", [Self.turnStarted(child, turn: "t2")])
        try await batch("done", [Self.turnEnded(child, turn: "t2")])
        try await settle(until: [.runEnded])
        #expect(news() == [.runEnded])
        #expect(try await events.pendingRequests(session: child).map(\.requestID) == ["q1"])

        f.runtime.attach(f.parent.id)
        await f.controller.deliverWaiting()
        let sent = try #require(f.runtime.sent.first)
        #expect(sent.text.contains("`api-retry-backoff` (\(child.uuidString)): run ended."), "\(sent.text)")
        #expect(!sent.text.contains("question"))
        await events.close()
        await follower.value
    }

    @Test("At delivery, a question the child's store has only answerable by message is left out")
    func messageOnlyQuestionAtDelivery() async throws {
        let f = Self.fixture(requests: true)
        let store = try #require(f.requests)
        f.runtime.attach(f.parent.id)
        f.controller.noteRuntimeEvents(
            childID: f.child.id, events: [Self.requestOpened(f.child.id, id: "q1", kind: .userInput)], requestOpen: true)
        store.set(f.child.id, [Self.request("q1", kind: .userInput, capability: .message)])
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty)
        #expect(f.controller.waiting.isEmpty)
        #expect(ChildNotice.isOpen(.live(supportsFeedback: nil)) && ChildNotice.isOpen(nil))
        #expect(!ChildNotice.isOpen(.message))
    }

    @Test("A parent whose runner went away on a question gets the notice after the message that answers it")
    func parentAwaitsAnswer() async throws {
        let f = Self.fixture()
        // No runner: it died, and recovery left its question for a message answer.
        f.controller.noteRuntimeEvents(childID: f.parent.id, events: [
            Self.turnEnded(f.parent.id, .failed),
            Self.requestOpened(f.parent.id, id: "q1", kind: .userInput, capability: .message),
        ], requestOpen: false)
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        await f.controller.deliverWaiting()
        #expect(f.runtime.starts.isEmpty, "no runner started for a turn without the answer")
        #expect(f.runtime.sent.isEmpty)
        #expect(f.logs.lines.contains { $0.contains("went away with a question open") })

        // The operator answers with a message: its turn starts the wait's end.
        _ = try await f.router.deliver(sessionID: f.parent.id, text: "Use Postgres\n", mode: .steer, origin: .operatorSend)
        f.controller.noteRuntimeEvents(childID: f.parent.id, events: [Self.turnStarted(f.parent.id)], requestOpen: false)
        f.runtime.attach(f.parent.id)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.count == 2)
        #expect(f.runtime.sent.last?.text.contains("PR #12 merged") == true)
        #expect(ChildNotice.awaitsAnswer(after: [Self.turnEnded(f.parent.id)]) == nil)
    }

    // MARK: - The child's latest state (review of #1906)

    @Test("A run that ended is no news once the child starts another turn; that turn's end is")
    func runEndedThenWorking() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id, turn: "running")
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id)], requestOpen: false)
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnStarted(f.child.id)], requestOpen: false)
        #expect(f.controller.waiting[f.parent.id]?.first?.events == [.prMerged], "the PR is still news")

        // A failed run, then another turn in the same batch: no news.
        let other = Self.child("other", parent: f.parent.id)
        f.appState.sessions.append(other)
        f.controller.noteRuntimeEvents(
            childID: other.id, events: [Self.turnEnded(other.id, .failed), Self.turnStarted(other.id)],
            requestOpen: false)
        #expect(f.controller.waiting[f.parent.id]?.map(\.childID) == [f.child.id])

        // That turn ends: news again.
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id)], requestOpen: false)
        f.runtime.attach(f.parent.id)
        await f.controller.deliverWaiting()
        let sent = try #require(f.runtime.sent.first)
        #expect(sent.text.contains(": PR #12 merged, then run ended."))
    }

    @Test("At delivery, a run that ended is left out if the child's runner is in a turn again")
    func runEndedCheckedAtDelivery() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id)
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id)], requestOpen: false)
        // Its next turn's start never reached the controller: the runner says so.
        f.runtime.attach(f.child.id, turn: "running")
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty, "nothing else to say")
        #expect(f.controller.waiting.isEmpty)

        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id)], requestOpen: false)
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        await f.controller.deliverWaiting()
        let sent = try #require(f.runtime.sent.first)
        #expect(sent.text.contains(": PR #12 merged. `crow get-session"), "\(sent.text)")
    }

    // MARK: - Delivery passes (review of #1906)

    @Test("The cap is checked before a terminal parent's pane is read")
    func capBeforePaneRead() async {
        let f = Self.fixture(parentRuntime: .terminal)
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        await f.controller.deliverWaiting()
        #expect(f.pane.typed.count == 1)
        f.pane.reads = 0
        f.clock.advance(minutes: 1)
        f.controller.noteRuntimeEvents(childID: f.child.id, events: [Self.turnEnded(f.child.id)], requestOpen: false)
        for _ in 0..<3 { await f.controller.deliverWaiting() }
        #expect(f.pane.reads == 0, "only capped news waits: no tmux read")
        #expect(f.pane.typed.count == 1)
    }

    @Test("A terminal parent held by a usage limit or an open prompt isn't read through tmux")
    func terminalHoldsBeforePaneRead() async {
        let f = Self.fixture(parentRuntime: .terminal)
        f.appState.hookState(for: f.parent.id).usageLimit = AgentUsageLimit(detectedAt: f.clock.now, source: .transcript)
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 12)
        await f.controller.deliverWaiting()
        f.appState.hookState(for: f.parent.id).usageLimit = nil
        f.appState.hookState(for: f.parent.id).pendingNotification = HookNotification(
            message: "Permission requested", notificationType: "permission_prompt")
        await f.controller.deliverWaiting()
        #expect(f.pane.reads == 0)
        #expect(f.pane.typed.isEmpty)
        f.appState.hookState(for: f.parent.id).pendingNotification = nil
        await f.controller.deliverWaiting()
        #expect(f.pane.reads > 0, "nothing else holds it: the pane is read")
        #expect(f.pane.typed.count == 1)
    }

    actor Gate {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            open = true
            for waiter in waiters { waiter.resume() }
            waiters = []
        }
    }

    @Test("A slow delivery to one parent holds up neither another parent nor the next pass, and isn't started twice")
    func slowParentDoesNotBlock() async throws {
        let f = Self.fixture()
        let other = Session(name: "other-parent", kind: .work, agentKind: .claudeCode, agentRuntime: .sdk)
        let otherChild = Self.child("other-child", parent: other.id)
        f.appState.sessions += [other, otherChild]
        f.runtime.attach(f.parent.id)
        f.runtime.attach(other.id)
        let gate = Gate()
        let slow = f.parent.id
        f.runtime.onSend = { session in if session == slow { await gate.wait() } }
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 1)
        f.controller.notePRFinished(childID: otherChild.id, merged: true, prNumber: 2)

        let first = f.controller.startDeliveries()
        #expect(first.count == 2)
        for _ in 0..<200 where !f.runtime.sent.contains(where: { $0.session == other.id }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(f.runtime.sent.map(\.session) == [other.id], "the other parent's notice went")
        #expect(f.controller.sending[slow] != nil)
        #expect(f.controller.startDeliveries().isEmpty, "the next pass doesn't start the slow one again")

        await gate.release()
        for task in first { await task.value }
        #expect(Set(f.runtime.sent.map(\.session)) == [slow, other.id])
        #expect(f.runtime.sent.count == 2)
    }

    // MARK: - Who sends news

    @Test("No news from a child with --no-notify, or a lineage-only child")
    func noNews() async {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id)
        let quiet = Self.child("quiet", parent: f.parent.id, notify: false)
        let lineage = Self.child("lineage", parent: f.parent.id, notify: nil)
        let orphan = Session(name: "top", kind: .work, agentKind: .claudeCode, agentRuntime: .sdk, notifyParent: true)
        f.appState.sessions += [quiet, lineage, orphan]
        for id in [quiet.id, lineage.id, orphan.id] {
            f.controller.notePRFinished(childID: id, merged: true, prNumber: 1)
        }
        await f.controller.deliverWaiting()
        #expect(f.controller.waiting.isEmpty)
        #expect(f.runtime.sent.isEmpty)
    }

    @Test("The child notice origin starts a stopped runner, and counts as Crow's own prompt")
    func origin() {
        #expect(AgentInputOrigin.childNotice.startsStoppedRunner)
        #expect(AgentInputOrigin.childNotice.attentionSource == .automation)
        #expect(AgentInputOrigin.childNotice.rawValue == "child_notice")
        // The AWS sign-in message (crow#2014) goes the same way: the session asked for it.
        #expect(AgentInputOrigin.awsSignIn.startsStoppedRunner && !AgentInputOrigin.awsSignIn.endsStop)
        #expect(AgentInputOrigin.awsSignIn.attentionSource == .automation)
        #expect(AgentInputOrigin.releaseCard.startsStoppedRunner && !AgentInputOrigin.releaseCard.endsStop)
        #expect(AgentInputOrigin.releaseCard.attentionSource == .automation)
    }

    @Test("Committed batches from the event store become news")
    func followsTheStore() async throws {
        let f = Self.fixture()
        let events = try AgentEventStore.inMemory()
        let follower = Task.detached { [controller = f.controller] in
            await ChildNoticeController.follow(events, controller: controller)
        }
        // The follower subscribes when it first runs: a batch committed
        // before then isn't seen, so try until one lands.
        for attempt in 1...100 where f.controller.waiting.isEmpty {
            try await events.append(session: f.child.id, events: [AgentEventInput(
                eventID: "e\(attempt)", event: Self.turnEnded(f.child.id))])
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(f.controller.waiting[f.parent.id]?.first?.events == [.runEnded])
        await events.close()
        await follower.value
    }

    // MARK: - The board poll

    @Test("A child completed for its merged or closed PR is news, with the PR's number")
    func completionHook() {
        let state = AppState()
        let child = Session(name: "child", kind: .work, agentKind: .claudeCode)
        let closed = Session(name: "closed", kind: .work, agentKind: .claudeCode)
        let ticketed = Session(name: "ticketed", kind: .work, agentKind: .claudeCode,
                               ticketURL: "https://github.com/foo/bar/issues/1")
        state.sessions = [child, closed, ticketed]
        let mergedURL = "https://github.com/foo/bar/pull/12"
        let closedURL = "https://github.com/foo/bar/pull/13"
        state.links[child.id] = [SessionLink(sessionID: child.id, label: "PR", url: mergedURL, linkType: .pr)]
        state.links[closed.id] = [SessionLink(sessionID: closed.id, label: "PR", url: closedURL, linkType: .pr)]
        state.onCompleteSession = { _ in }
        let tracker = IssueTracker(
            appState: state, providerManager: ProviderManager(),
            store: JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("crow-child-notice-\(UUID().uuidString)")))
        final class Heard { var events: [(UUID, Bool, Int?)] = [] }
        let heard = Heard()
        tracker.onSessionPRFinished = { heard.events.append(($0, $1, $2)) }
        func pr(_ url: String, _ state: String, _ number: Int) -> IssueTracker.ViewerPR {
            IssueTracker.ViewerPR(
                number: number, url: url, state: state, mergeable: "UNKNOWN", mergeStateStatus: "UNKNOWN",
                reviewDecision: "", isDraft: false, headRefName: "", headRefOid: "", baseRefName: "",
                repoNameWithOwner: "", labels: [], linkedIssueReferences: [], checksState: "", failedCheckNames: [],
                latestReviewStates: [], viewerLastReviewedAt: nil)
        }
        tracker.completion.autoCompleteFinishedSessions(
            openIssues: [], closedIssueURLs: ["https://github.com/foo/bar/issues/1"],
            viewerPRs: [pr(mergedURL, "MERGED", 12), pr(closedURL, "CLOSED", 13)], prDataComplete: true)
        #expect(heard.events.count == 2, "an issue closing isn't a PR event")
        #expect(heard.events.contains { $0.0 == child.id && $0.1 && $0.2 == 12 })
        #expect(heard.events.contains { $0.0 == closed.id && !$0.1 && $0.2 == 13 })
    }
}
