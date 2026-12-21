import Foundation
import Testing
import CrowCore
import CrowIPC
@testable import CrowEngine

/// crow#1828: crowd's snooze controller. It starts and ends a snooze, and its
/// 30 s check wakes a snoozed session for its timer or for an event newer
/// than the snooze, with no browser open. No store and no runner: AppState
/// holds the signals the controller reads.
@Suite("Session snooze controller (crow#1828)")
@MainActor
struct SessionSnoozeControllerTests {
    final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_797_000_000)
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    struct Fixture {
        let appState: AppState
        let clock: Clock
        let controller: SessionSnoozeController
        let sdk: Session
        let term: Session
        let flag: FlagBox
    }

    final class FlagBox { var on = true }

    static func fixture() -> Fixture {
        let appState = AppState()
        var sdk = Session(name: "sdk-work", kind: .work)
        sdk.agentRuntime = .sdk
        let term = Session(name: "term-work", kind: .work)
        let manager = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager)
        appState.sessions = [manager, sdk, term]
        let clock = Clock()
        let flag = FlagBox()
        let controller = SessionSnoozeController(
            appState: appState, store: nil, isEnabled: { flag.on }, now: { [clock] in clock.now })
        return Fixture(appState: appState, clock: clock, controller: controller, sdk: sdk, term: term, flag: flag)
    }

    static func stamp(_ date: Date) -> String { SessionSnoozeController.iso(date) }

    func session(_ f: Fixture, _ id: UUID) -> Session { f.appState.sessions.first { $0.id == id }! }

    func runtime(
        _ f: Fixture, _ id: UUID, request: AgentRuntimeRequest? = nil, run: AgentRunStatus? = nil, endedAt: Date? = nil
    ) {
        f.appState.hookState(for: id).runtimeStatus = RuntimeSessionStatus(
            runner: .live, activity: request == nil ? .idle : .waiting, agentState: .idle, pendingRequest: request,
            latestRunStatus: run, latestRunCompletedAt: endedAt.map(Self.stamp))
    }

    func request(_ kind: AgentRequestKind, at: Date) -> AgentRuntimeRequest {
        AgentRuntimeRequest(
            requestID: UUID().uuidString, turnID: "t1", kind: kind, status: .pending,
            responseCapability: .live(supportsFeedback: true), createdAt: Self.stamp(at))
    }

    // MARK: - Snooze and unsnooze

    @Test("Snoozing records until, when and the PR events, and the flag gates both verbs")
    func snoozeRecordsTheFields() throws {
        let f = Self.fixture()
        let until = f.clock.now.addingTimeInterval(3600)
        let s = try f.controller.snooze(sessionID: f.sdk.id, until: until, wakeOn: [.closed, .review, .closed])
        #expect(s.snoozedUntil == until)
        #expect(s.snoozedAt == f.clock.now)
        #expect(s.snoozeWakeOn == [.review, .closed])
        #expect(session(f, f.sdk.id).isSnoozed)

        f.flag.on = false
        #expect(throws: SessionSnoozeController.SnoozeError.off) {
            try f.controller.snooze(sessionID: f.term.id, until: until, wakeOn: [])
        }
        #expect(throws: SessionSnoozeController.SnoozeError.off) {
            try f.controller.unsnooze(sessionID: f.sdk.id)
        }
        #expect(!session(f, f.term.id).isSnoozed)
    }

    @Test("The primary Manager, a pending approval and a past time are refused; a pending question is not")
    func refusals() throws {
        let f = Self.fixture()
        let until = f.clock.now.addingTimeInterval(3600)
        #expect(throws: SessionSnoozeController.SnoozeError.self) {
            try f.controller.snooze(sessionID: AppState.managerSessionID, until: until, wakeOn: [])
        }
        #expect(throws: SessionSnoozeController.SnoozeError.sessionNotFound) {
            try f.controller.snooze(sessionID: UUID(), until: until, wakeOn: [])
        }
        #expect(throws: SessionSnoozeController.SnoozeError.self) {
            try f.controller.snooze(sessionID: f.sdk.id, until: f.clock.now, wakeOn: [])
        }

        runtime(f, f.sdk.id, request: request(.command, at: f.clock.now.addingTimeInterval(-30)))
        #expect(throws: SessionSnoozeController.SnoozeError.self) {
            try f.controller.snooze(sessionID: f.sdk.id, until: until, wakeOn: [])
        }
        #expect(!session(f, f.sdk.id).isSnoozed)

        f.appState.hookState(for: f.term.id).pendingNotification = HookNotification(
            message: "Allow Bash?", notificationType: "permission_prompt", timestamp: f.clock.now)
        #expect(throws: SessionSnoozeController.SnoozeError.self) {
            try f.controller.snooze(sessionID: f.term.id, until: until, wakeOn: [])
        }

        // A question already open is "ask me later": allowed, and it doesn't wake it.
        runtime(f, f.sdk.id, request: request(.userInput, at: f.clock.now.addingTimeInterval(-30)))
        try f.controller.snooze(sessionID: f.sdk.id, until: until, wakeOn: [])
        f.clock.advance(60)
        f.controller.tick()
        #expect(session(f, f.sdk.id).isSnoozed)
    }

    @Test("Unsnoozing ends it with no Woke pill; a session that isn't snoozed is left alone")
    func unsnoozeIsNotAWake() throws {
        let f = Self.fixture()
        try f.controller.snooze(sessionID: f.sdk.id, until: f.clock.now.addingTimeInterval(3600), wakeOn: [.checks])
        let result = try f.controller.unsnooze(sessionID: f.sdk.id)
        #expect(result.wasSnoozed)
        let s = session(f, f.sdk.id)
        #expect(!s.isSnoozed && s.snoozedAt == nil && s.snoozeWakeOn.isEmpty)
        #expect(s.lastSnoozeWakeAt == nil)
        #expect(!s.snoozeWokeUnseen)
        #expect(try f.controller.unsnooze(sessionID: f.sdk.id).wasSnoozed == false)
    }

    @Test("A snooze doesn't touch updatedAt: it isn't activity")
    func snoozeKeepsUpdatedAt() throws {
        let f = Self.fixture()
        let before = session(f, f.sdk.id).updatedAt
        try f.controller.snooze(sessionID: f.sdk.id, until: f.clock.now.addingTimeInterval(60), wakeOn: [])
        f.clock.advance(60)
        f.controller.tick()
        #expect(session(f, f.sdk.id).updatedAt == before)
    }

    // MARK: - Waking

    @Test("The timer wakes it on the first check at or past its time; indefinitely never does")
    func timerWakes() throws {
        let f = Self.fixture()
        try f.controller.snooze(sessionID: f.sdk.id, until: f.clock.now.addingTimeInterval(3600), wakeOn: [])
        try f.controller.snooze(sessionID: f.term.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        f.clock.advance(3599)
        f.controller.tick()
        #expect(session(f, f.sdk.id).isSnoozed)
        f.clock.advance(SessionSnooze.checkInterval)
        f.controller.tick()
        let woke = session(f, f.sdk.id)
        #expect(!woke.isSnoozed)
        #expect(woke.lastSnoozeWakeAt == f.clock.now)
        #expect(woke.lastSnoozeWakeReason == .timer)
        #expect(woke.snoozeWokeUnseen, "Woke pill until it is opened")
        f.clock.advance(86_400 * 365)
        f.controller.tick()
        #expect(session(f, f.term.id).isSnoozed)
    }

    @Test("crowd's loop checks at start and every 30 s, with no browser involved")
    func loopChecksOnItsOwn() throws {
        let f = Self.fixture()
        #expect(SessionSnooze.checkInterval == 30)
        try f.controller.snooze(sessionID: f.sdk.id, until: f.clock.now.addingTimeInterval(10), wakeOn: [])
        f.clock.advance(10)
        f.controller.start()
        defer { f.controller.stop() }
        #expect(session(f, f.sdk.id).lastSnoozeWakeReason == .timer, "a snooze due while crowd was down ends at start")
    }

    @Test("A new approval or question wakes an SDK session; one from before the snooze does not")
    func sdkRequestsWake() throws {
        let f = Self.fixture()
        let snoozedAt = f.clock.now
        try f.controller.snooze(sessionID: f.sdk.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        runtime(f, f.sdk.id, request: request(.userInput, at: snoozedAt.addingTimeInterval(-1)))
        f.controller.tick()
        #expect(session(f, f.sdk.id).isSnoozed)
        f.clock.advance(30)
        runtime(f, f.sdk.id, request: request(.fileChange, at: f.clock.now))
        f.controller.tick()
        #expect(session(f, f.sdk.id).lastSnoozeWakeReason == .approval)

        // Answered, so it can be snoozed again.
        runtime(f, f.sdk.id)
        try f.controller.snooze(sessionID: f.sdk.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        f.clock.advance(30)
        runtime(f, f.sdk.id, request: request(.userInput, at: f.clock.now))
        f.controller.tick()
        #expect(!session(f, f.sdk.id).isSnoozed)
        #expect(session(f, f.sdk.id).lastSnoozeWakeReason == .question)
    }

    @Test("A failed run wakes it; a finished run never does")
    func runsWake() throws {
        let f = Self.fixture()
        try f.controller.snooze(sessionID: f.sdk.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        runtime(f, f.sdk.id, run: .failed, endedAt: f.clock.now.addingTimeInterval(-60))
        f.controller.tick()
        #expect(session(f, f.sdk.id).isSnoozed, "it failed before the snooze")
        f.clock.advance(30)
        runtime(f, f.sdk.id, run: .completed, endedAt: f.clock.now)
        f.controller.tick()
        #expect(session(f, f.sdk.id).isSnoozed, "a finished run is not a wake")
        f.clock.advance(30)
        runtime(f, f.sdk.id, run: .failed, endedAt: f.clock.now)
        f.controller.tick()
        #expect(session(f, f.sdk.id).lastSnoozeWakeReason == .failedRun)
    }

    @Test("A terminal session wakes on attention newer than the snooze")
    func terminalAttentionWakes() throws {
        let f = Self.fixture()
        f.appState.hookState(for: f.term.id).pendingNotification = HookNotification(
            message: "Which one?", notificationType: "question", timestamp: f.clock.now.addingTimeInterval(-5))
        try f.controller.snooze(sessionID: f.term.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        f.controller.tick()
        #expect(session(f, f.term.id).isSnoozed)
        f.clock.advance(30)
        f.appState.hookState(for: f.term.id).pendingNotification = HookNotification(
            message: "Allow Bash?", notificationType: "permission_prompt", timestamp: f.clock.now)
        f.controller.tick()
        #expect(session(f, f.term.id).lastSnoozeWakeReason == .approval)
    }

    @Test("A terminal notification that isn't a permission prompt or a question neither refuses nor wakes")
    func otherTerminalNotificationsAreNotRequests() throws {
        // Grok passes its raw `Notification` type through, idle-at-prompt
        // included; OpenCode sets `bridge_unavailable`.
        for type in ["idle_prompt", "notification", "bridge_unavailable"] {
            let f = Self.fixture()
            f.appState.hookState(for: f.term.id).pendingNotification = HookNotification(
                message: "Grok needs your input", notificationType: type, timestamp: f.clock.now.addingTimeInterval(-5))
            #expect(!SessionSnoozeController.pendingApproval(
                session(f, f.term.id), appState: f.appState), "\(type) isn't an approval")
            try f.controller.snooze(sessionID: f.term.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
            f.clock.advance(30)
            f.appState.hookState(for: f.term.id).pendingNotification = HookNotification(
                message: "Grok needs your input", notificationType: type, timestamp: f.clock.now)
            f.controller.tick()
            #expect(session(f, f.term.id).isSnoozed, "\(type) doesn't wake it")
            #expect(session(f, f.term.id).lastSnoozeWakeReason == nil)
        }
    }

    @Test("Only the operator's own message wakes it")
    func operatorMessageWakes() async throws {
        let f = Self.fixture()
        let router = AgentInputRouter(
            appState: f.appState, runtime: nil,
            terminal: .init(canSend: { _ in true }, deliver: { _, _ in }), snooze: f.controller)
        f.appState.terminals[f.term.id] = [
            SessionTerminal(sessionID: f.term.id, name: "Claude Code", cwd: "/work", isManaged: true),
        ]
        try f.controller.snooze(sessionID: f.term.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        for origin in [AgentInputOrigin.session, .mcp, .autoRespond, .quickAction, .heldPrompt, .mergeNotice,
                       .scheduledJob] {
            try await router.deliver(sessionID: f.term.id, text: "status?\n", mode: .queue, origin: origin)
            #expect(session(f, f.term.id).isSnoozed, "\(origin) doesn't end the snooze")
        }
        try await router.deliver(sessionID: f.term.id, text: "wake up\n", mode: .queue, origin: .operatorSend)
        #expect(session(f, f.term.id).lastSnoozeWakeReason == .operatorMessage)
        #expect(!session(f, f.term.id).isSnoozed)
    }

    /// The SDK composer's queue, with a snooze controller on its router. The
    /// controller's clock is real time, as the queue's is.
    func queueFixture() throws -> (queue: AgentComposerTests.Fixture, controller: SessionSnoozeController) {
        let f = try AgentComposerTests.fixture()
        let controller = SessionSnoozeController(appState: f.appState, store: nil, isEnabled: { true })
        f.base.router.snooze = controller
        return (f, controller)
    }

    func snoozed(_ f: AgentComposerTests.Fixture) -> Session { f.appState.sessions.first { $0.id == f.sdk.id }! }

    @Test("A message queued before the snooze doesn't wake it when the queue sends it")
    func queuedBeforeTheSnoozeDoesNotWake() async throws {
        let (f, controller) = try queueFixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "and then the tests", id: AgentComposerTests.id(1))
        try controller.snooze(sessionID: f.sdk.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])

        f.runtime.attach(f.sdk.id, turn: "idle")
        await f.queue.turnEnded(sessionID: f.sdk.id, status: "completed")
        #expect(f.runtime.sent.map(\.text) == ["and then the tests"], "the queue still sends it")
        #expect(snoozed(f).isSnoozed, "sending it isn't the operator acting")
        #expect(snoozed(f).lastSnoozeWakeReason == nil)
    }

    @Test("A message queued while snoozed wakes it when it is queued, not when it goes")
    func queuedWhileSnoozedWakesAtOnce() async throws {
        let (f, controller) = try queueFixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try controller.snooze(sessionID: f.sdk.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])

        // Another session's queued message isn't the operator's.
        try await f.queue.enqueue(
            sessionID: f.sdk.id, text: "from a sibling", id: AgentComposerTests.id(1), origin: .session)
        #expect(snoozed(f).isSnoozed)

        try await f.queue.enqueue(sessionID: f.sdk.id, text: "one more thing", id: AgentComposerTests.id(2))
        #expect(f.runtime.sent.isEmpty, "still waiting for the turn")
        #expect(!snoozed(f).isSnoozed)
        #expect(snoozed(f).lastSnoozeWakeReason == .operatorMessage)
    }

    @Test("Send now on a message queued before the snooze is the operator acting now: it wakes")
    func sendNowWakes() async throws {
        let (f, controller) = try queueFixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "steer this", id: AgentComposerTests.id(1))
        try controller.snooze(sessionID: f.sdk.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        _ = try await f.queue.sendNow(sessionID: f.sdk.id, id: nil)
        #expect(f.runtime.sent.map(\.text) == ["steer this"])
        #expect(snoozed(f).lastSnoozeWakeReason == .operatorMessage)
    }

    @Test("A time past the indefinite sentinel (a huge --for) is stored as indefinitely")
    func untilPastTheSentinelIsIndefinitely() throws {
        let f = Self.fixture()
        // `--for 1000000w` lands in the year ~21000, past 9999-12-31.
        let s = try f.controller.snooze(
            sessionID: f.sdk.id, until: f.clock.now.addingTimeInterval(1_000_000 * 7 * 86_400), wakeOn: [])
        #expect(s.snoozedUntil == SessionSnooze.indefiniteUntil)
        #expect(SessionSnooze.isIndefinite(s.snoozedUntil!))
        // A time short of it is kept as given.
        let year4001 = Date.distantFuture
        #expect(try f.controller.snooze(sessionID: f.sdk.id, until: year4001, wakeOn: []).snoozedUntil == year4001)
    }

    @Test("PR events wake only when picked, and only on a change after the snooze")
    func prEventsWake() throws {
        let f = Self.fixture()
        var pr = PRStatus(checksPass: .failing)
        pr.isOpen = true
        pr.headSha = "a"
        f.appState.prStatus[f.sdk.id] = pr
        try f.controller.snooze(sessionID: f.sdk.id, until: SessionSnooze.indefiniteUntil, wakeOn: [.checks, .closed])
        f.controller.tick()
        #expect(session(f, f.sdk.id).isSnoozed, "checks were failing when it was snoozed")

        pr.checksPass = .passing
        f.appState.prStatus[f.sdk.id] = pr
        f.controller.tick()
        #expect(session(f, f.sdk.id).isSnoozed)
        pr.checksPass = .failing
        f.appState.prStatus[f.sdk.id] = pr
        f.controller.tick()
        #expect(session(f, f.sdk.id).lastSnoozeWakeReason == .checks)

        // Not picked: a change request leaves it asleep.
        try f.controller.snooze(sessionID: f.sdk.id, until: SessionSnooze.indefiniteUntil, wakeOn: [.closed])
        f.clock.advance(30)
        pr.lastChangesRequestedAt = f.clock.now
        f.appState.prStatus[f.sdk.id] = pr
        f.controller.tick()
        #expect(session(f, f.sdk.id).isSnoozed)
        pr.mergeable = .merged
        f.appState.prStatus[f.sdk.id] = pr
        f.controller.tick()
        #expect(session(f, f.sdk.id).lastSnoozeWakeReason == .closed)
    }

    @Test("After a restart the first check only records the PR")
    func restartBaseline() throws {
        let f = Self.fixture()
        var s = session(f, f.sdk.id)
        s.snoozedUntil = SessionSnooze.indefiniteUntil
        s.snoozedAt = f.clock.now.addingTimeInterval(-600)
        s.snoozeWakeOn = [.checks, .closed]
        f.appState.sessions[f.appState.sessions.firstIndex { $0.id == s.id }!] = s
        var pr = PRStatus(checksPass: .failing)
        pr.isOpen = false
        f.appState.prStatus[s.id] = pr
        let fresh = SessionSnoozeController(
            appState: f.appState, store: nil, isEnabled: { true }, now: { [clock = f.clock] in clock.now })
        fresh.tick()
        #expect(session(f, s.id).isSnoozed, "a failing, closed PR found on the first look wakes nothing")
    }

    @Test("A session completed or archived while snoozed leaves the snooze, with no wake")
    func finishedSessionEndsTheSnooze() throws {
        let f = Self.fixture()
        try f.controller.snooze(sessionID: f.sdk.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        try f.controller.snooze(sessionID: f.term.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        var changes = 0
        f.controller.onChange = { changes += 1 }
        f.appState.sessions[f.appState.sessions.firstIndex { $0.id == f.sdk.id }!].status = .completed
        f.controller.tick()
        #expect(!session(f, f.sdk.id).isSnoozed)
        #expect(session(f, f.sdk.id).lastSnoozeWakeAt == nil, "not a wake")
        #expect(session(f, f.term.id).isSnoozed)
        #expect(changes == 1)
        #expect(throws: SessionSnoozeController.SnoozeError.self) {
            try f.controller.snooze(sessionID: f.sdk.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        }
    }

    @Test("With the trial off, the check ends every snooze left over")
    func flagOffEndsSnoozes() throws {
        let f = Self.fixture()
        try f.controller.snooze(sessionID: f.sdk.id, until: SessionSnooze.indefiniteUntil, wakeOn: [])
        var changes = 0
        f.controller.onChange = { changes += 1 }
        f.flag.on = false
        f.controller.tick()
        let s = session(f, f.sdk.id)
        #expect(!s.isSnoozed)
        #expect(s.lastSnoozeWakeAt == nil, "not a wake")
        #expect(changes == 1)
    }

    @Test("The session JSON carries the snooze fields")
    func jsonFields() throws {
        let f = Self.fixture()
        let until = f.clock.now.addingTimeInterval(3600)
        try f.controller.snooze(sessionID: f.sdk.id, until: until, wakeOn: [.review])
        let fields = SessionSnoozeJSON.fields(for: session(f, f.sdk.id))
        #expect(Set(fields.keys) == Set(SessionSnoozeJSON.fieldNames))
        #expect(fields["snoozed_until"] == .string(Self.stamp(until)))
        #expect(fields["snoozed_at"] == .string(Self.stamp(f.clock.now)))
        #expect(fields["snooze_wake_on"] == .array([.string("review")]))
        #expect(fields["last_snooze_wake_at"] == .null)
        #expect(fields["snooze_woke"] == .bool(false))
    }
}
