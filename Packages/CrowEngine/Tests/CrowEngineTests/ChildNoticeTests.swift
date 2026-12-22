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
    }

    final class Flag: @unchecked Sendable { var on = true }

    struct Fixture {
        let appState: AppState
        let runtime: FakeAgentRuntime
        let pane: Pane
        let clock: Clock
        let flag: Flag
        let controller: ChildNoticeController
        let parent: Session
        let child: Session
        let logs: Logs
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

    static func fixture(parentRuntime: AgentRuntime = .sdk) -> Fixture {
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
        let flag = Flag()
        let router = AgentInputRouter(
            appState: appState, runtime: runtime,
            terminal: .init(
                canSend: { _ in pane.canSend },
                deliver: { terminal, text in pane.typed.append((terminal.id, text)) },
                paneCommand: { _ in pane.command }),
            now: { clock.now })
        let controller = ChildNoticeController(
            appState: appState, router: router, isEnabled: { flag.on }, now: { clock.now })
        let logs = Logs()
        controller.log = { logs.lines.append($0) }
        return Fixture(
            appState: appState, runtime: runtime, pane: pane, clock: clock, flag: flag, controller: controller,
            parent: parent, child: child, logs: logs)
    }

    static func event(_ session: UUID, _ body: AgentRuntimeEventBody) -> AgentRuntimeEvent {
        AgentRuntimeEvent(sessionID: session, at: "2027-01-15T08:00:00.000Z", body: body)
    }

    static func turnEnded(_ session: UUID, _ status: AgentRunStatus = .completed, imported: Bool? = nil)
        -> AgentRuntimeEvent
    {
        event(session, .turnCompleted(AgentRuntimeTurnCompleted(
            turnID: "t-\(UUID().uuidString.prefix(6))", status: status,
            usage: AgentRuntimeTurnUsage(totalInputTokens: 10, outputTokens: 5), durationMs: 1_000,
            imported: imported)))
    }

    static func requestOpened(
        _ session: UUID, id: String, kind: AgentRequestKind = .command, status: AgentRequestStatus = .pending,
        tool: String? = "Bash"
    ) -> AgentRuntimeEvent {
        event(session, .requestOpened(AgentRuntimeRequest(
            requestID: id, turnID: "t1", kind: kind, status: status,
            responseCapability: .live(supportsFeedback: true), createdAt: "2027-01-15T08:00:00Z", toolName: tool)))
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
        ], requestOpen: false)
        #expect(said.map(\.entry.event) == [.runEnded, .runFailed, .question, .approval])
        #expect(said.map(\.requestID) == [nil, nil, "q1", "a1"])
        #expect(said.last?.entry.detail == "Bash")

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

    // MARK: - Who sends news

    @Test("No news from a child with --no-notify, a lineage-only child, or while the trial is off")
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
        f.flag.on = false
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 1)
        await f.controller.deliverWaiting()
        #expect(f.controller.waiting.isEmpty)
        #expect(f.runtime.sent.isEmpty)
    }

    @Test("News waiting when the trial is turned off is dropped")
    func flagTurnedOff() async {
        let f = Self.fixture()
        f.runtime.attach(f.parent.id, turn: "running")
        f.controller.notePRFinished(childID: f.child.id, merged: true, prNumber: 1)
        f.flag.on = false
        await f.controller.deliverWaiting()
        #expect(f.controller.waiting.isEmpty)
        #expect(f.logs.drops.first?.contains("threads.children trial is off") == true)
        f.flag.on = true
        f.runtime.attach(f.parent.id)
        await f.controller.deliverWaiting()
        #expect(f.runtime.sent.isEmpty)
    }

    @Test("The child notice origin starts a stopped runner, and counts as Crow's own prompt")
    func origin() {
        #expect(AgentInputOrigin.childNotice.startsStoppedRunner)
        #expect(AgentInputOrigin.childNotice.attentionSource == .automation)
        #expect(AgentInputOrigin.childNotice.rawValue == "child_notice")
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
