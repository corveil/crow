import Foundation
import Testing
import CrowCore
import CrowIPC
import CrowPersistence
@testable import CrowEngine

/// crow#1987: what puts a session under Needs you, what a snooze compares with
/// what was there when it began, and the move to Later after a week idle. No
/// store and no runner: AppState holds the signals.
@Suite("Session needs and the four states (crow#1987)")
@MainActor
struct SessionNeedsTests {
    typealias Snooze = SessionSnoozeControllerTests

    static func fixture() -> Snooze.Fixture {
        let f = Snooze.fixture()
        f.controller.config = { AppConfig() }
        // Made when the clock starts, so the week counts from there.
        for i in f.appState.sessions.indices {
            f.appState.sessions[i].createdAt = f.clock.now
            f.appState.sessions[i].updatedAt = f.clock.now
        }
        return f
    }

    static let pr = "https://github.com/acme/api/pull/7"

    func session(_ f: Snooze.Fixture, _ id: UUID) -> Session { f.appState.sessions.first { $0.id == id }! }

    func edit(_ f: Snooze.Fixture, _ id: UUID, _ change: (inout Session) -> Void) {
        change(&f.appState.sessions[f.appState.sessions.firstIndex { $0.id == id }!])
    }

    func kinds(_ f: Snooze.Fixture, _ id: UUID) -> [SessionNeedKind] {
        SessionNeeds.needs(for: session(f, id), appState: f.appState, config: AppConfig(), now: f.clock.now).map(\.kind)
    }

    func state(_ f: Snooze.Fixture, _ id: UUID) -> SessionState {
        let s = session(f, id)
        return SessionState.of(s, needs: SessionNeeds.needs(
            for: s, appState: f.appState, config: AppConfig(), now: f.clock.now))
    }

    func notify(_ f: Snooze.Fixture, _ type: String?) {
        f.appState.hookState(for: f.term.id).pendingNotification = type.map {
            HookNotification(message: "Look", notificationType: $0, timestamp: f.clock.now)
        }
    }

    func block(_ f: Snooze.Fixture, _ id: UUID) {
        f.appState.autoMergeState[id] = AutoMergeState(
            phase: .blocked, reason: "direct-merge-failed", message: "GitHub refused the merge.", permanent: true)
    }

    func linkPR(_ f: Snooze.Fixture, _ id: UUID) {
        f.appState.links[id] = [SessionLink(sessionID: id, label: "PR #7", url: Self.pr, linkType: .pr)]
    }

    // MARK: - What needs the operator

    @Test("A release that waits on you is a need of the session that works on it, a Manager's too")
    func releaseWaits() {
        let f = Self.fixture()
        func row(_ id: UUID?, _ version: String, waits: Bool, holdsLane: Bool = false) -> JSONValue {
            .object([
                "session_id": id.map { .string($0.uuidString.lowercased()) } ?? .null, "holds_lane": .bool(holdsLane), "repo": .string("acme/api"),
                "version": .string(version),
                "waits_on_you": waits
                    ? .object(["text": .string("Tag v\(version)"), "since": .string("2026-12-26T10:00:00Z")]) : .null,
            ])
        }
        let manager = Session(name: "Manager 2", kind: .manager)
        f.appState.sessions.append(manager)
        // Newest first: the first one that waits is the need.
        let waits = ReleaseRPC.waits(in: .array([
            row(f.sdk.id, "3", waits: false), row(f.sdk.id, "2", waits: true),
            row(f.sdk.id, "1", waits: true), row(manager.id, "5", waits: true),
            .object(["id": .string("acme/api@9"), "unreadable": .string("damaged")]),
        ]))
        #expect(waits.count == 3)
        #expect(waits.first?.need == SessionNeed(
            .release, message: "acme/api 2: Tag v2", since: Date(timeIntervalSince1970: 1_798_279_200),
            ids: ["acme/api 2 2026-12-26T10:00:00Z: Tag v2"]))
        f.appState.releaseWaits = waits
        #expect(kinds(f, f.sdk.id) == [.release])
        #expect(kinds(f, manager.id) == [.release])
        #expect(state(f, f.sdk.id) == .needsYou)

        edit(f, f.sdk.id) { $0.status = .completed }
        #expect(kinds(f, f.sdk.id).isEmpty)
        #expect(state(f, f.sdk.id) == .done)

        // One that other releases wait for (crow#2019): only its card frees
        // them, so it asks when its session is over, or gone, or never was.
        let primary = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager)
        f.appState.sessions.append(primary)
        f.appState.releaseWaits = ReleaseRPC.waits(in: .array([row(f.sdk.id, "2", waits: true, holdsLane: true)]))
        #expect(kinds(f, f.sdk.id) == [.release])
        #expect(state(f, f.sdk.id) == .needsYou)
        #expect(kinds(f, primary.id).isEmpty)
        for gone in [UUID(), nil] {
            f.appState.releaseWaits = ReleaseRPC.waits(in: .array([row(gone, "2", waits: true, holdsLane: true)]))
            #expect(kinds(f, primary.id) == [.release])
            #expect(kinds(f, manager.id).isEmpty)
            f.appState.releaseWaits = ReleaseRPC.waits(in: .array([row(gone, "2", waits: true)]))
            #expect(kinds(f, primary.id).isEmpty)
        }
    }

    @Test("An idle session needs nothing and is under Working")
    func idleIsWorking() {
        let f = Self.fixture()
        #expect(kinds(f, f.sdk.id).isEmpty)
        #expect(state(f, f.sdk.id) == .working)
        #expect(state(f, f.term.id) == .working)
    }

    @Test("A question, an approval, a plan and a failed run on the SDK")
    func sdkNeeds() {
        let f = Self.fixture()
        func request(_ kind: AgentRequestKind, tool: String? = nil) -> AgentRuntimeRequest {
            AgentRuntimeRequest(
                requestID: "r1", turnID: "t1", kind: kind, status: .pending,
                responseCapability: .live(supportsFeedback: true), createdAt: Snooze.stamp(f.clock.now), toolName: tool)
        }
        func runtime(_ request: AgentRuntimeRequest?, run: AgentRunStatus? = nil) {
            f.appState.hookState(for: f.sdk.id).runtimeStatus = RuntimeSessionStatus(
                runner: .live, activity: request != nil || run == .failed ? .waiting : .idle, agentState: .idle,
                pendingRequest: request, latestRunStatus: run, latestRunCompletedAt: Snooze.stamp(f.clock.now))
        }
        runtime(request(.userInput))
        #expect(kinds(f, f.sdk.id) == [.question])
        runtime(request(.command, tool: "Bash"))
        #expect(kinds(f, f.sdk.id) == [.approval])
        runtime(request(.command, tool: "ExitPlanMode"))
        #expect(kinds(f, f.sdk.id) == [.plan])
        runtime(request(.permission, tool: "exit_plan_mode"))
        #expect(kinds(f, f.sdk.id) == [.plan], "Grok Build's plan")
        runtime(nil, run: .failed)
        #expect(kinds(f, f.sdk.id) == [.runFailed])
        #expect(state(f, f.sdk.id) == .needsYou)
        runtime(nil, run: .completed)
        #expect(kinds(f, f.sdk.id).isEmpty, "a finished run asks for nothing")
    }

    @Test("A terminal agent's question and prompt; sitting at its prompt is not one")
    func terminalNeeds() {
        let f = Self.fixture()
        for (type, kind) in [("question", SessionNeedKind.question), ("permission_prompt", .approval),
                             ("bridge_unavailable", .attention)] {
            notify(f, type)
            #expect(kinds(f, f.term.id) == [kind], "\(type)")
        }
        notify(f, "idle_prompt")
        #expect(kinds(f, f.term.id).isEmpty)
    }

    @Test("A terminal agent's failed turn needs you; a background permission prompt after a good one doesn't")
    func terminalFailedTurn() {
        let f = Self.fixture()
        let hook = f.appState.hookState(for: f.term.id)
        func turnEnds(_ activity: AgentActivityState) {
            hook.activityState = activity
            hook.applyTurnEnd(AgentStateTransition(newActivityState: activity, lastTopLevelStopAt: .set(f.clock.now)))
        }
        turnEnds(.done)
        notify(f, "permission_prompt")
        hook.activityState = .waiting
        #expect(kinds(f, f.term.id) == [.approval])
        notify(f, nil)
        #expect(kinds(f, f.term.id).isEmpty, "approved; the main turn ended well")

        turnEnds(.waiting)
        #expect(kinds(f, f.term.id) == [.runFailed])
        let restarted = SessionHookState()
        restarted.apply(hook.persistedSnapshot)
        #expect(restarted.lastTurnFailed, "a crowd restart keeps it")
        hook.applyTurnEnd(AgentStateTransition(newActivityState: .working, lastTopLevelStopAt: .clear))
        #expect(!hook.lastTurnFailed)
    }

    @Test("An agent that exited needs you, and what it asked is stale")
    func exited() {
        let f = Self.fixture()
        let pane = SessionTerminal(sessionID: f.term.id, name: "Claude Code", cwd: "/work", isManaged: true)
        f.appState.terminals[f.term.id] = [pane]
        f.appState.agentExitedTerminals[pane.id] = AgentExitMark(since: f.clock.now)
        notify(f, "question")
        #expect(kinds(f, f.term.id) == [.agentExited])
    }

    @Test("A blocked merge and a stuck rebase, until the PR closes; one that will retry is Crow's")
    func pullRequests() {
        let f = Self.fixture()
        block(f, f.term.id)
        f.appState.autoRebaseState[f.term.id] = AutoRebaseState(
            phase: .blocked, reason: "dirty", message: "The worktree has changes.", permanent: true)
        #expect(kinds(f, f.term.id) == [.mergeBlocked, .rebaseStuck])

        var closed = PRStatus(checksPass: .passing)
        closed.isOpen = false
        f.appState.prStatus[f.term.id] = closed
        #expect(kinds(f, f.term.id).isEmpty)

        f.appState.prStatus[f.term.id] = nil
        f.appState.autoMergeState[f.term.id] = AutoMergeState(
            phase: .stalled, reason: "checks", message: "Waiting for checks.", permanent: false)
        f.appState.autoRebaseState[f.term.id] = AutoRebaseState(
            phase: .stalled, reason: "dirty", message: "Trying again.", permanent: false)
        #expect(kinds(f, f.term.id).isEmpty)
    }

    @Test("An approved PR needs you only while its setting is Ask me")
    func approvedAskMe() {
        let f = Self.fixture()
        linkPR(f, f.term.id)
        f.appState.mergeAsks[f.term.id] = MergeAsk(
            message: "PR #7 is approved.", prURL: Self.pr, prNumber: 7, since: f.clock.now)
        edit(f, f.term.id) { $0.mergeSetting = .chosen(.ask) }
        #expect(kinds(f, f.term.id) == [.mergeAsk])
        edit(f, f.term.id) { $0.mergeSetting = .chosen(.hold) }
        #expect(kinds(f, f.term.id).isEmpty)
    }

    @Test("A review with no verdict is finished and needs you, until its PR closes or a newer review runs")
    func failedReview() {
        let f = Self.fixture()
        var review = Session(name: "review", status: .completed, kind: .review, createdAt: f.clock.now)
        review.reviewFailure = "the agent stopped"
        f.appState.sessions.append(review)
        linkPR(f, review.id)
        #expect(state(f, review.id) == .needsYou)

        var newer = Session(name: "again", kind: .review, createdAt: f.clock.now.addingTimeInterval(60))
        newer.reviewFailure = nil
        f.appState.sessions.append(newer)
        linkPR(f, newer.id)
        #expect(state(f, review.id) == .done)

        f.appState.sessions.removeLast()
        var merged = PRStatus(checksPass: .passing)
        merged.mergeable = .merged
        f.appState.prStatus[review.id] = merged
        #expect(state(f, review.id) == .done)
    }

    @Test("Snoozed is Later whatever waits, finished is Done, and the row carries both fields")
    func statesAndFields() throws {
        let f = Self.fixture()
        block(f, f.term.id)
        #expect(state(f, f.term.id) == .needsYou)
        try f.controller.snooze(sessionID: f.term.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        #expect(state(f, f.term.id) == .later)
        let s = session(f, f.term.id)
        let fields = SessionNeeds.fields(for: s, needs: SessionNeeds.needs(for: s, appState: f.appState, config: nil))
        #expect(fields["state"] == .string("later"))
        #expect(fields["needs_you"]?.arrayValue?.first?.objectValue?["kind"] == .string("merge_blocked"),
                "a snoozed session still says what it was set aside with")
        edit(f, f.sdk.id) { $0.status = .completed }
        #expect(state(f, f.sdk.id) == .done)
    }

    // MARK: - A snooze wakes for something new only

    @Test("What was already there doesn't wake it; something new, or back again, does")
    func newNeedsWake() throws {
        let f = Self.fixture()
        block(f, f.term.id)
        try f.controller.snooze(sessionID: f.term.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        f.controller.tick()
        #expect(session(f, f.term.id).isSnoozed, "it was blocked when it was snoozed")

        f.appState.autoMergeState[f.term.id] = nil
        f.controller.tick()
        #expect(session(f, f.term.id).isSnoozed)
        block(f, f.term.id)
        f.controller.tick()
        #expect(session(f, f.term.id).lastSnoozeWakeReason == .mergeBlocked)
    }

    @Test("A release that starts to wait wakes its session, and says so")
    func releaseWakes() throws {
        let f = Self.fixture()
        try f.controller.snooze(sessionID: f.term.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        f.controller.tick()
        #expect(session(f, f.term.id).isSnoozed)
        f.appState.releaseWaits = [ReleaseWait(
            session: f.term.id, need: SessionNeed(.release, message: "acme/api v2: Ready to tag"))]
        f.controller.tick()
        #expect(session(f, f.term.id).lastSnoozeWakeReason == .release)
    }

    /// The rows `ReleaseRPC.sessionsJSON` sends for these waits.
    func waiting(_ id: UUID, _ waits: [(version: String, text: String, since: String)]) -> [ReleaseWait] {
        ReleaseRPC.waits(in: .array(waits.map {
            .object([
                "session_id": .string(id.uuidString), "repo": .string("acme/api"), "version": .string($0.version),
                "waits_on_you": .object(["text": .string($0.text), "since": .string($0.since)]),
            ])
        }))
    }

    @Test("Another need of a kind that was there wakes it: the check compares the need, not its kind", arguments: [
        SnoozeWakeReason.release, .secondPR, .mergeBlocked, .rebaseStuck, .mergeAsk, .reviewStopped, .attention,
    ])
    func anotherOfTheSameKindWakes(kind: SnoozeWakeReason) throws {
        let f = Self.fixture()
        let id = f.term.id
        linkPR(f, id)
        edit(f, id) { $0.mergeSetting = .chosen(.ask) }
        f.appState.prStatus[id] = PRStatus(reviewStatus: .changesRequested)
        func offer(_ number: Int) -> SessionPROffer {
            SessionPROffer(
                sessionID: id, url: "https://github.com/acme/api/pull/\(number)", number: number, repo: "acme/api",
                branch: "b\(number)", reasons: [.worktree], since: f.clock.now)
        }
        func put(_ step: Int) {
            switch kind {
            case .release:
                f.appState.releaseWaits = waiting(id, [step == 1
                    ? ("2", "The run takes far longer than usual. Look at it", "2026-12-26T10:00:00Z")
                    : ("2", "The deploy failed. Decide how to go on", "2026-12-26T10:20:00Z")])
            case .secondPR: f.appState.prOffers[id] = step == 1 ? [offer(8)] : [offer(8), offer(9)]
            case .mergeBlocked:
                f.appState.autoMergeState[id] = AutoMergeState(
                    phase: .blocked, reason: "reason-\(step)", message: "Blocked.", permanent: true)
            case .rebaseStuck:
                f.appState.autoRebaseState[id] = AutoRebaseState(
                    phase: .blocked, reason: "reason-\(step)", message: "Stuck.", permanent: true)
            case .mergeAsk:
                // Its PR link was edited to another approved PR.
                let url = "https://github.com/acme/api/pull/\(step)"
                f.appState.links[id] = [SessionLink(sessionID: id, label: "PR", url: url, linkType: .pr)]
                f.appState.mergeAsks[id] = MergeAsk(
                    message: "Approved.", prURL: url, prNumber: step, since: f.clock.now)
            case .reviewStopped:
                f.appState.reviewPromptStops[id] = ReviewPromptStop(
                    message: "Stopped.", since: Date(timeIntervalSince1970: Double(step)))
            default:
                f.appState.hookState(for: id).pendingNotification = HookNotification(
                    message: "Raised \(step)", notificationType: "bridge_unavailable", timestamp: f.clock.now)
            }
        }
        put(1)
        #expect(kinds(f, id).count == 1)
        try f.controller.snooze(sessionID: id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        f.clock.advance(60)
        put(1)
        f.controller.tick()
        #expect(session(f, id).isSnoozed, "the same need, seen again, isn't new")
        put(2)
        f.controller.tick()
        #expect(session(f, id).lastSnoozeWakeReason == kind)
    }

    @Test("A second release that waits wakes it, and one of two that is answered doesn't")
    func twoReleases() throws {
        let f = Self.fixture()
        let id = f.term.id
        let two = ("2", "Tag v2", "2026-12-26T10:00:00Z"), three = ("3", "Tag v3", "2026-12-26T11:00:00Z")
        f.appState.releaseWaits = waiting(id, [three, two])
        try f.controller.snooze(sessionID: id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        f.appState.releaseWaits = waiting(id, [two])
        f.controller.tick()
        #expect(session(f, id).isSnoozed)
        f.appState.releaseWaits = waiting(id, [three, two])
        f.controller.tick()
        #expect(session(f, id).lastSnoozeWakeReason == .release)
    }

    @Test("Right after crowd starts nothing is compared, so a restart wakes nothing")
    func settles() throws {
        let f = Self.fixture()
        try f.controller.snooze(sessionID: f.term.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        f.controller.start()
        defer { f.controller.stop() }
        block(f, f.term.id)
        f.controller.tick()
        #expect(session(f, f.term.id).isSnoozed)
        f.clock.advance(SessionSnooze.needsSettle)
        f.controller.tick()
        #expect(session(f, f.term.id).lastSnoozeWakeReason == .mergeBlocked)
    }

    // MARK: - An exit only the pane shows

    final class Panes {
        var commands: [UUID: String]? = [:]
    }

    /// A second Manager on a terminal, whose exit monitor marks nothing, and
    /// the tmux read crowd wires in.
    func extraManager(_ f: Snooze.Fixture) -> (id: UUID, pane: UUID, panes: Panes) {
        let manager = Session(
            name: "Manager 2", kind: .manager, createdAt: f.clock.now, updatedAt: f.clock.now)
        let pane = SessionTerminal(sessionID: manager.id, name: "Manager", cwd: "/work", command: "claude")
        f.appState.sessions.append(manager)
        f.appState.terminals[manager.id] = [pane]
        let panes = Panes()
        panes.commands = [pane.id: "claude"]
        f.controller.paneCommands = { panes.commands }
        return (manager.id, pane.id, panes)
    }

    @Test("An extra Manager at a bare shell needs you on its row, and so never moves to Later")
    func exitedManagerStays() {
        let f = Self.fixture()
        let m = extraManager(f)
        m.panes.commands = [m.pane: "zsh"]
        let row = SessionNeeds.needs(
            for: session(f, m.id), appState: f.appState, config: AppConfig(), paneCommands: m.panes.commands,
            now: f.clock.now)
        #expect(row.map(\.kind) == [.agentExited])
        f.clock.advance(SessionSnooze.idleLimit)
        f.controller.tick()
        #expect(!session(f, m.id).isSnoozed)
        m.panes.commands = nil
        f.controller.tick()
        #expect(!session(f, m.id).isSnoozed, "tmux didn't answer, so nobody knows")
        m.panes.commands = [m.pane: "claude"]
        f.controller.tick()
        #expect(session(f, m.id).snoozedForIdle, "running and idle, it goes")
    }

    @Test("A snoozed extra Manager wakes when its agent exits, on the second check that says so")
    func exitedManagerWakes() throws {
        let f = Self.fixture()
        let m = extraManager(f)
        try f.controller.snooze(sessionID: m.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        m.panes.commands = [m.pane: "zsh"]
        f.controller.tick()
        #expect(session(f, m.id).isSnoozed, "one read can fall between two processes")
        m.panes.commands = [m.pane: "claude"]
        f.controller.tick()
        m.panes.commands = [m.pane: "zsh"]
        f.controller.tick()
        #expect(session(f, m.id).isSnoozed, "it was back in between")
        f.controller.tick()
        #expect(session(f, m.id).lastSnoozeWakeReason == .agentExited)
    }

    @Test("One snoozed after its agent exited isn't woken by that, even when a tmux read fails")
    func knownExitStaysKnown() throws {
        let f = Self.fixture()
        let m = extraManager(f)
        for first in [[m.pane: "zsh"], nil] as [[UUID: String]?] {
            m.panes.commands = first
            try f.controller.snooze(sessionID: m.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
            for read in [[m.pane: "zsh"], nil, [m.pane: "zsh"], [m.pane: "zsh"]] as [[UUID: String]?] {
                m.panes.commands = read
                f.controller.tick()
                #expect(session(f, m.id).isSnoozed)
            }
        }
    }

    // MARK: - A week idle

    @Test("Idle for 7 days, a session moves to Later by itself, and the primary Manager never does")
    func aWeekIdle() {
        let f = Self.fixture()
        f.clock.advance(SessionSnooze.idleLimit - 1)
        f.controller.tick()
        #expect(!session(f, f.term.id).isSnoozed)
        f.clock.advance(1)
        f.controller.tick()
        for id in [f.term.id, f.sdk.id] {
            let s = session(f, id)
            #expect(s.snoozedUntil == SessionSnooze.indefiniteUntil && s.snoozedForIdle)
            #expect(state(f, id) == .later)
            #expect(SessionSnoozeJSON.fields(for: s)["snoozed_for_idle"] == .bool(true))
        }
        #expect(!session(f, AppState.managerSessionID).isSnoozed)
    }

    @Test("It comes back when something needs you, and when its agent works again")
    func comesBack() {
        let f = Self.fixture()
        f.clock.advance(SessionSnooze.idleLimit)
        f.controller.tick()
        f.clock.advance(30)
        notify(f, "question")
        f.appState.hookState(for: f.sdk.id).activityState = .working
        f.controller.tick()
        #expect(session(f, f.term.id).lastSnoozeWakeReason == .question)
        #expect(state(f, f.term.id) == .needsYou)
        #expect(!session(f, f.sdk.id).isSnoozed)
        #expect(session(f, f.sdk.id).lastSnoozeWakeAt == nil, "back at work, with no Woke pill")
    }

    /// A turn as each kind of session reports it, all of it between two checks.
    enum ShortTurn: CaseIterable { case terminal, terminalAfterRestart, sdk }

    @Test("It comes back after a turn that fell between two checks", arguments: ShortTurn.allCases)
    func comesBackAfterAShortTurn(turn: ShortTurn) {
        let f = Self.fixture()
        let id = turn == .sdk ? f.sdk.id : f.term.id
        let hook = f.appState.hookState(for: id)
        // Its last turn from before the move doesn't count.
        hook.lastPromptAt = f.clock.now
        hook.lastTopLevelStopAt = f.clock.now
        f.clock.advance(SessionSnooze.idleLimit)
        f.controller.tick()
        f.clock.advance(30)
        f.controller.tick()
        #expect(session(f, id).snoozedForIdle)

        let started = f.clock.now.addingTimeInterval(5), ended = f.clock.now.addingTimeInterval(20)
        switch turn {
        case .terminal:
            hook.lastPromptAt = started
            hook.lastTopLevelStopAt = ended
        case .terminalAfterRestart:
            // Only the turn's end is stored.
            hook.lastPromptAt = nil
            hook.lastTopLevelStopAt = ended
        case .sdk:
            hook.runtimeStatus = RuntimeSessionStatus(
                runner: .live, activity: .idle, agentState: .idle,
                latestRunStatus: .completed, latestRunCompletedAt: Snooze.stamp(ended))
        }
        f.clock.advance(30)
        f.controller.tick()
        #expect(!session(f, id).isSnoozed)
        #expect(session(f, id).lastSnoozeWakeAt == nil, "nothing needs you, so no Woke pill")
        #expect(state(f, id) == .working)
        f.clock.advance(30)
        f.controller.tick()
        #expect(!session(f, id).isSnoozed, "a new week starts")
    }

    @Test("A short turn that ends in a question is a wake")
    func shortTurnThatAsks() {
        let f = Self.fixture()
        f.clock.advance(SessionSnooze.idleLimit)
        f.controller.tick()
        f.clock.advance(15)
        f.appState.hookState(for: f.term.id).lastPromptAt = f.clock.now
        notify(f, "question")
        f.clock.advance(15)
        f.controller.tick()
        #expect(session(f, f.term.id).lastSnoozeWakeReason == .question)
    }

    @Test("A short turn doesn't end a snooze the operator started")
    func shortTurnInAnOperatorsSnooze() throws {
        let f = Self.fixture()
        try f.controller.snooze(sessionID: f.term.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        f.clock.advance(15)
        f.appState.hookState(for: f.term.id).lastPromptAt = f.clock.now
        f.appState.hookState(for: f.term.id).lastTopLevelStopAt = f.clock.now
        f.clock.advance(15)
        f.controller.tick()
        #expect(session(f, f.term.id).isSnoozed)
    }

    @Test("Turned off, nothing moves")
    func turnedOff() {
        let f = Self.fixture()
        f.controller.config = {
            var config = AppConfig()
            config.sidebar.moveIdleToLater = false
            return config
        }
        f.clock.advance(SessionSnooze.idleLimit * 4)
        f.controller.tick()
        #expect(f.appState.sessions.allSatisfy { !$0.isSnoozed })
    }

    @Test("Opening it, waiting on you, working, a usage limit and a live child each keep it where it is")
    func notIdle() {
        let week = SessionSnooze.idleLimit
        let cases: [(String, (Snooze.Fixture) -> Void)] = [
            ("opened yesterday", { f in
                self.edit(f, f.term.id) { $0.lastVisitedAt = f.clock.now.addingTimeInterval(-86_400) }
            }),
            ("merge blocked", { f in self.block(f, f.term.id) }),
            ("working", { f in f.appState.hookState(for: f.term.id).activityState = .working }),
            ("a live child", { f in
                f.appState.sessions.append(Session(
                    name: "child", createdAt: f.clock.now, updatedAt: f.clock.now,
                    parentSessionID: f.term.id, notifyParent: true))
            }),
        ]
        for (name, arrange) in cases {
            let f = Self.fixture()
            f.clock.advance(week)
            arrange(f)
            f.controller.tick()
            #expect(!session(f, f.term.id).isSnoozed, "\(name)")
            #expect(session(f, f.sdk.id).isSnoozed, "\(name): the other one goes")
        }
    }

    @Test("After the upgrade a terminal session gets a whole week: nobody recorded it being opened before")
    func upgradeGivesAWeek() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-needs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = Self.fixture()
        let store = JSONStore(directory: dir)
        let controller = SessionSnoozeController(
            appState: f.appState, store: store, now: { [clock = f.clock] in clock.now })
        controller.config = { AppConfig() }
        f.clock.advance(SessionSnooze.idleLimit * 2)
        let upgraded = f.clock.now
        controller.tick()
        #expect(!session(f, f.term.id).isSnoozed)
        #expect(session(f, f.sdk.id).isSnoozed, "an SDK session's visits were recorded all along")
        f.clock.advance(SessionSnooze.idleLimit)
        controller.tick()
        #expect(session(f, f.term.id).isSnoozed)
        #expect(store.data.terminalVisitsSince == upgraded)
    }

    @Test("Unsnoozed by hand, it gets a new week")
    func unsnoozeRestartsTheWeek() throws {
        let f = Self.fixture()
        f.clock.advance(SessionSnooze.idleLimit)
        f.controller.tick()
        try f.controller.unsnooze(sessionID: f.term.id)
        f.clock.advance(SessionSnooze.idleLimit - 1)
        f.controller.tick()
        #expect(!session(f, f.term.id).isSnoozed)
        f.clock.advance(1)
        f.controller.tick()
        #expect(session(f, f.term.id).isSnoozed)
    }
}
