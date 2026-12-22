import Foundation
import Testing
import CrowCodex
import CrowCore
import CrowProvider
@testable import CrowEngine

/// CROW-1541: a Codex session at its usage limit shows that state instead of
/// Done, and auto-respond prompts sent meanwhile are held, then delivered once
/// after the reset. Rollout lines are the 0.166.0 capture used by
/// `CodexUsageLimitTests`; the clock is fake throughout.
@Suite("UsageLimitMonitor")
@MainActor
struct UsageLimitMonitorTests {

    /// Mutable fakes the monitor's IO reads. Tests run on the main actor.
    final class Rig: @unchecked Sendable {
        var rollout = ""
        var hasRollout = true
        var pane: String?
        var now = Date(timeIntervalSince1970: 1796241000) // 2026-12-02T19:50:00Z
        var keys: [[String]] = []
        var delivered: [String] = []
    }

    nonisolated static func iso(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

    static let limitedTurn = """
        {"timestamp":"2026-12-02T19:49:17.896Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1","started_at":1796240957}}
        {"timestamp":"2026-12-02T19:49:18.146Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"codex","primary":{"used_percent":100.0,"window_minutes":300,"resets_at":1796252767},"secondary":{"used_percent":42.0,"window_minutes":10080,"resets_at":1796339167}}}}
        {"timestamp":"2026-12-02T19:49:18.152Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","last_agent_message":null,"error":{"message":"You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again at 6:06 PM.","codex_error_info":"usage_limit_exceeded"}}}
        """
    /// `resets_at` 1796252767 = 23:06:07Z.
    static let reset = Date(timeIntervalSince1970: 1796252767)

    static func turn(_ id: String, startedAt: String, endedAt: String, limitResetsAt: Int? = nil) -> String {
        let start = #"{"timestamp":"\#(startedAt)","type":"event_msg","payload":{"type":"task_started","turn_id":"\#(id)"}}"#
        guard let resets = limitResetsAt else {
            return start + "\n" + #"{"timestamp":"\#(endedAt)","type":"event_msg","payload":{"type":"task_complete","turn_id":"\#(id)","last_agent_message":"ok"}}"#
        }
        return [
            start,
            #"{"timestamp":"\#(endedAt)","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":100.0,"resets_at":\#(resets)}}}}"#,
            #"{"timestamp":"\#(endedAt)","type":"event_msg","payload":{"type":"task_complete","turn_id":"\#(id)","error":{"message":"You’ve hit your usage limit. Try again later.","codex_error_info":"usage_limit_exceeded"}}}"#,
        ].joined(separator: "\n")
    }

    @MainActor
    struct Fixture {
        let appState: AppState
        let session: Session
        let terminal: SessionTerminal
        let rig: Rig
        let coordinator: AutoRespondCoordinator
        let monitor: UsageLimitMonitor
        var state: SessionHookState { appState.hookState(for: session.id) }

        func failingChecks() -> PRStatusTransition {
            PRStatusTransition(
                kind: .checksFailing, sessionID: session.id,
                prURL: "https://github.com/corveil/crow/pull/1", prNumber: 1)
        }
    }

    func fixture(
        agent: AgentKind = .codex, runtime: AgentRuntime = .terminal, conversationID: String? = "thread-1"
    ) -> Fixture {
        let appState = AppState()
        var session = Session(name: "codex-work", agentKind: agent, agentRuntime: runtime)
        session.harnessConversationID = conversationID
        appState.sessions.append(session)
        let terminal = SessionTerminal(sessionID: session.id, name: "Codex", cwd: "/work", isManaged: true)
        appState.terminals[session.id] = [terminal]
        appState.terminalReadiness[terminal.id] = .agentLaunched
        appState.hookState(for: session.id).activityState = .done

        let rig = Rig()
        rig.rollout = Self.limitedTurn
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(),
            settingsProvider: { AutoRespondSettings(respondToChangesRequested: true, respondToFailedChecks: true) },
            delivery: .init(canSend: { _ in true }, deliver: { _, text in rig.delivered.append(text) }))
        let monitor = UsageLimitMonitor(
            appState: appState, autoRespond: coordinator,
            io: .init(
                rolloutPath: { _ in rig.hasRollout ? "/sessions/rollout-thread-1.jsonl" : nil },
                readTail: { _ in rig.hasRollout ? ("\(rig.rollout.count)", rig.rollout) : nil },
                capture: { _ in rig.pane },
                sendKeys: { _, keys in rig.keys.append(keys) },
                now: { rig.now },
                timeZone: TimeZone(identifier: "America/New_York")!))
        return Fixture(
            appState: appState, session: session, terminal: terminal, rig: rig,
            coordinator: coordinator, monitor: monitor)
    }

    // MARK: State

    @Test func limitShowsOnTheCardInsteadOfDone() throws {
        let f = fixture()
        f.monitor.tick()
        let limit = try #require(f.state.usageLimit)
        #expect(limit.source == .transcript)
        #expect(limit.resetsAt == Self.reset)
        #expect(f.state.activityState == .waiting)

        let fields = AgentStateReport.fields(
            for: f.session, appState: f.appState, paneCommands: [f.terminal.id: "codex"], now: f.rig.now)
        #expect(fields["agent_state"] == .string("usage_limited"))
        guard case .object(let ul)? = fields["usage_limit"] else {
            Issue.record("usage_limit missing"); return
        }
        #expect(ul["resets_at"] == .string("2026-12-02T23:06:07Z"))
        #expect(ul["source"] == .string("transcript"))
    }

    @Test func notLimitedSessionsReportNullUsageLimit() {
        let f = fixture()
        f.rig.rollout = Self.turn("t0", startedAt: "2026-12-02T19:40:00Z", endedAt: "2026-12-02T19:41:00Z")
        f.monitor.tick()
        #expect(f.state.usageLimit == nil)
        #expect(f.state.activityState == .done)
        let fields = AgentStateReport.fields(
            for: f.session, appState: f.appState, paneCommands: [f.terminal.id: "codex"], now: f.rig.now)
        #expect(fields["usage_limit"] == .null)
    }

    @Test func otherAgentsAreIgnored() {
        let f = fixture(agent: .claudeCode)
        f.monitor.tick()
        #expect(f.state.usageLimit == nil)
    }

    @Test func clearsWhenTheResetTimePasses() {
        let f = fixture()
        f.monitor.tick()
        #expect(f.state.usageLimit != nil)
        f.rig.now = Self.reset.addingTimeInterval(1)
        f.monitor.tick()
        #expect(f.state.usageLimit == nil)
        // Review of #1581: the `.waiting` the limit set is undone. Left as it
        // was, with no notification and no `Stop`, readiness reads it as a
        // permission prompt and the sidebar pulses Waiting.
        #expect(f.state.activityState == .idle)
        let fields = AgentStateReport.fields(
            for: f.session, appState: f.appState, paneCommands: [f.terminal.id: "codex"], now: f.rig.now)
        #expect(fields["agent_state"] == .string("idle"))
    }

    @Test func aRealPromptStaysWaitingWhenTheLimitEnds() {
        let f = fixture()
        f.monitor.tick()
        f.state.pendingNotification = HookNotification(message: "Allow?", notificationType: "permission_prompt")
        f.rig.now = Self.reset.addingTimeInterval(1)
        f.monitor.tick()
        #expect(f.state.usageLimit == nil)
        #expect(f.state.activityState == .waiting)
    }

    @Test func clearsWhenTheAgentRunsAgainBeforeTheReset() {
        let f = fixture()
        f.monitor.tick()
        f.rig.rollout += "\n" + Self.turn("t2", startedAt: "2026-12-02T20:00:00Z", endedAt: "2026-12-02T20:01:00Z")
        f.rig.now = Self.iso("2026-12-02T20:01:30Z")
        f.monitor.tick()
        #expect(f.state.usageLimit == nil)
    }

    /// Review of #1581: a clear that proves nothing about the account (a
    /// relaunch's reset, `SessionStart`, a late `PostToolUse`) must not let
    /// the next pass paste a held prompt while the rollout still ends on the
    /// limit. The limit is put back, and the prompt stays held.
    @Test func aClearWithoutANewTurnIsRestoredAndKeepsHolding() {
        let f = fixture()
        f.monitor.tick()
        f.coordinator.handle([f.failingChecks()])
        // What `resetForAgentRelaunch` / a `SessionStart` leave behind, with
        // the limit cleared as the old hook handler did.
        f.state.usageLimit = nil
        f.state.activityState = .idle
        f.monitor.tick()
        #expect(f.state.usageLimit?.resetsAt == Self.reset)
        #expect(f.state.activityState == .waiting)
        #expect(f.rig.delivered.isEmpty)
        #expect(f.coordinator.held[f.session.id]?.count == 1)
    }

    @Test func aRelaunchKeepsTheLimit() {
        let f = fixture()
        f.monitor.tick()
        f.state.resetForAgentRelaunch()
        #expect(f.state.usageLimit != nil)
    }

    @Test func onlyANewTurnsHooksClearTheLimit() {
        #expect(AgentUsageLimit.clearingHookEvents == ["UserPromptSubmit", "PreToolUse"])
    }

    @Test func aPromptAcceptedAfterTheLimitIsNotUndoneButHoldsUntilTheTurnShows() {
        let f = fixture()
        f.monitor.tick()
        f.coordinator.handle([f.failingChecks()])
        // The operator typed a prompt and Codex accepted it (`UserPromptSubmit`
        // clears the limit) before the rollout shows the new turn.
        f.state.lastPromptAt = Self.iso("2026-12-02T19:55:00Z")
        f.state.usageLimit = nil
        f.state.activityState = .done
        f.rig.now = Self.iso("2026-12-02T19:55:05Z")
        f.monitor.tick()
        #expect(f.state.usageLimit == nil)
        // Not proof the limit is over yet: nothing is sent.
        #expect(f.rig.delivered.isEmpty)

        // The new turn ran to completion: now the held prompt goes.
        f.rig.rollout += "\n" + Self.turn(
            "t2", startedAt: "2026-12-02T19:55:00Z", endedAt: "2026-12-02T19:56:00Z")
        f.rig.now = Self.iso("2026-12-02T19:56:10Z")
        f.monitor.tick()
        #expect(f.rig.delivered.count == 1)
    }

    @Test func handingOffToAnotherHarnessClearsTheLimit() {
        let f = fixture()
        f.monitor.tick()
        #expect(f.state.usageLimit != nil)
        f.appState.sessions[0].agentKind = .claudeCode
        f.monitor.tick()
        #expect(f.state.usageLimit == nil)
        #expect(f.state.activityState == .idle)
    }

    /// crow#1872: a Codex session on the SDK runtime has no pane, and its
    /// runner reports its own limit: the monitor never reads its rollout.
    @Test func anSDKCodexSessionIsNotWatched() {
        let f = fixture(runtime: .sdk)
        #expect(!UsageLimitMonitor.watches(f.session))
        #expect(UsageLimitMonitor.watches(fixture().session))
        f.monitor.tick()
        #expect(f.state.usageLimit == nil)
        #expect(f.rig.keys.isEmpty)
    }

    /// A terminal Codex session switched to the SDK drops the limit this
    /// monitor applied; one the runtime reported stays.
    @Test func switchingToTheSDKClearsTheTerminalLimitOnly() {
        let f = fixture()
        f.monitor.tick()
        #expect(f.state.usageLimit?.source == .transcript)
        f.appState.sessions[0].agentRuntime = .sdk
        f.monitor.tick()
        #expect(f.state.usageLimit == nil)
        #expect(f.state.activityState == .idle)

        let runtime = fixture(runtime: .sdk)
        runtime.state.usageLimit = AgentUsageLimit(detectedAt: runtime.rig.now, resetsAt: Self.reset, source: .runtime)
        runtime.monitor.tick()
        #expect(runtime.state.usageLimit?.source == .runtime)
    }

    /// Review of #1581: the first read happens in `start`, before the loop's
    /// first sleep, so a restart's first board refresh is already held.
    @Test func startReadsBeforeItsFirstSleep() {
        let f = fixture()
        f.monitor.start()
        defer { f.monitor.stop() }
        #expect(f.state.usageLimit != nil)
        f.coordinator.handle([f.failingChecks()])
        #expect(f.rig.delivered.isEmpty)
    }

    /// Review of #1581: `crowd` starts the monitor and keeps no reference to
    /// it, so the loop must own it. A weak capture let it go as soon as
    /// `start()` returned, after one tick.
    @Test func theLoopKeepsTheMonitorAliveUntilStopped() async {
        let f = fixture()
        weak var started: UsageLimitMonitor?
        do {
            let monitor = UsageLimitMonitor(
                appState: f.appState, autoRespond: f.coordinator,
                io: .init(
                    rolloutPath: { _ in nil }, readTail: { _ in nil },
                    capture: { _ in nil }, sendKeys: { _, _ in },
                    now: { Date() }, timeZone: .current))
            monitor.start()
            started = monitor
        }
        #expect(started != nil)
        started?.stop()
        // Cancelling wakes the loop's sleep; once the task ends it lets go.
        for _ in 0..<500 where started != nil {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(started == nil)
    }

    @Test func aPastLimitReadAfterARestartIsNotShown() {
        let f = fixture()
        f.rig.now = Self.reset.addingTimeInterval(3600)
        f.monitor.tick()
        #expect(f.state.usageLimit == nil)
        #expect(f.state.activityState == .done)
    }

    // MARK: Pane fallback

    @Test func paneIsReadOnlyWithoutARollout() throws {
        let f = fixture(conversationID: nil)
        f.rig.hasRollout = false
        f.rig.pane = """
            › Please explain why your usage limits matter

            ■ You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again
            at 6:06 PM.

            › Ask Codex to do anything
            """
        f.monitor.tick()
        let limit = try #require(f.state.usageLimit)
        #expect(limit.source == .pane)
        #expect(limit.resetsAt == Self.iso("2026-12-02T23:06:00Z"))
    }

    /// Review of #1581: Codex leaves the banner up until the next turn. Read
    /// after 6:06 PM its bare time rolls to tomorrow, which must not put the
    /// limit back once its reset has passed: the held prompt goes out.
    @Test func aPaneBannerLeftUpPastItsResetStaysCleared() {
        let f = fixture(conversationID: nil)
        f.rig.hasRollout = false
        f.rig.pane = """
            › Fix the build

            ■ You’ve hit your usage limit. Try again at 6:06 PM.

            › Ask Codex to do anything
            """
        f.monitor.tick()
        #expect(f.state.usageLimit?.resetsAt == Self.iso("2026-12-02T23:06:00Z"))
        f.coordinator.handle([f.failingChecks()])

        f.rig.now = Self.iso("2026-12-02T23:07:00Z")
        f.monitor.tick()
        f.rig.now = Self.iso("2026-12-02T23:07:10Z")
        f.monitor.tick()
        #expect(f.state.usageLimit == nil)
        #expect(f.state.activityState == .idle)
        #expect(f.rig.delivered.count == 1)

        // Review of #1581: Codex accepts the held prompt (`UserPromptSubmit`
        // moves `lastPromptAt` and sets `.working`) while the old banner is
        // still the pane's last cell. With a new pane turn id, the same text
        // re-parses as tomorrow's 6:06 PM; it must not read as a new limit,
        // requeue the prompt and send it a second time.
        f.state.lastPromptAt = Self.iso("2026-12-02T23:07:11Z")
        f.state.activityState = .working
        f.rig.now = Self.iso("2026-12-02T23:07:22Z")
        f.monitor.tick()
        #expect(f.state.usageLimit == nil)
        #expect(f.state.activityState == .working)
        #expect(f.coordinator.held[f.session.id]?.isEmpty ?? true)

        f.rig.pane = """
            › Fix the failing checks

            • Fixed the build.

            › Ask Codex to do anything
            """
        f.state.activityState = .done
        f.rig.now = Self.iso("2026-12-02T23:08:30Z")
        f.monitor.tick()
        f.rig.now = Self.iso("2026-12-02T23:08:40Z")
        f.monitor.tick()
        #expect(f.rig.delivered.count == 1)
        #expect(f.coordinator.inFlightDeliveredAt(sessionID: f.session.id) == nil)

        // Review of #1581: once the banner has gone, the next day's limit is a
        // new one even though its text is the same ("6:06 PM" again). It shows,
        // and the next auto-respond prompt is held, not pasted into it.
        f.rig.pane = """
            › Fix the failing checks

            ■ You’ve hit your usage limit. Try again at 6:06 PM.

            › Ask Codex to do anything
            """
        f.rig.now = Self.iso("2026-12-03T19:50:00Z")
        f.monitor.tick()
        #expect(f.state.usageLimit?.resetsAt == Self.iso("2026-12-03T23:06:00Z"))
        #expect(f.state.activityState == .waiting)
        f.coordinator.handle([f.failingChecks()])
        #expect(f.rig.delivered.count == 1)
        #expect(f.coordinator.held[f.session.id]?.count == 1)
    }

    @Test func paneConversationAboutLimitsDoesNotFlipTheState() {
        let f = fixture(conversationID: nil)
        f.rig.hasRollout = false
        f.rig.pane = """
            › Codex usage limit shows the card as Done ("You've hit your usage limit … try again at 12:19 PM")

            • The banner is "■ You’ve hit your usage limit. Try again at 12:19 PM."

            › Ask Codex to do anything
            """
        f.monitor.tick()
        #expect(f.state.usageLimit == nil)
        #expect(f.state.activityState == .done)
    }

    // MARK: Held prompts

    @Test func autoRespondIsHeldThenDeliveredOnceAfterTheReset() {
        let f = fixture()
        f.monitor.tick()
        // Two transitions for the same PR during the limit: one held prompt.
        f.coordinator.handle([f.failingChecks()])
        f.coordinator.handle([f.failingChecks()])
        #expect(f.rig.delivered.isEmpty)
        #expect(f.coordinator.held[f.session.id]?.count == 1)

        // Before the reset: still held.
        f.rig.now = Self.reset.addingTimeInterval(-60)
        f.monitor.tick()
        #expect(f.rig.delivered.isEmpty)

        // After it: delivered exactly once, however many passes run.
        f.rig.now = Self.reset.addingTimeInterval(30)
        f.monitor.tick()
        f.monitor.tick()
        #expect(f.rig.delivered.count == 1)
        #expect(f.rig.delivered.first?.hasPrefix("Crow detected failing CI checks") == true)
        #expect(f.coordinator.inFlightDeliveredAt(sessionID: f.session.id) != nil)

        // The agent takes it: a turn starts after the delivery and finishes.
        f.rig.rollout += "\n" + Self.turn(
            "t2", startedAt: "2026-12-02T23:06:40Z", endedAt: "2026-12-02T23:09:00Z")
        f.rig.now = Self.iso("2026-12-02T23:09:10Z")
        f.monitor.tick()
        #expect(f.coordinator.inFlightDeliveredAt(sessionID: f.session.id) == nil)
        #expect(!f.coordinator.hasHeldPrompts(sessionID: f.session.id))
        f.monitor.tick()
        #expect(f.rig.delivered.count == 1)
    }

    @Test func aPromptThatHitsTheLimitAgainIsHeldAgainNotLost() {
        let f = fixture()
        f.monitor.tick()
        f.coordinator.handle([f.failingChecks()])
        f.rig.now = Self.reset.addingTimeInterval(30)
        f.monitor.tick()
        #expect(f.rig.delivered.count == 1)

        // The reset time was optimistic: the delivered prompt's turn fails too.
        let nextReset = 1796260000 // 01:06:40Z
        f.rig.rollout += "\n" + Self.turn(
            "t2", startedAt: "2026-12-02T23:06:40Z", endedAt: "2026-12-02T23:06:41Z",
            limitResetsAt: nextReset)
        f.rig.now = Self.iso("2026-12-02T23:06:50Z")
        f.monitor.tick()
        #expect(f.state.usageLimit?.resetsAt == Date(timeIntervalSince1970: TimeInterval(nextReset)))
        #expect(f.coordinator.held[f.session.id]?.count == 1)
        #expect(f.rig.delivered.count == 1)

        f.rig.now = Date(timeIntervalSince1970: TimeInterval(nextReset + 30))
        f.monitor.tick()
        #expect(f.rig.delivered.count == 2)
    }

    @Test func theRateLimitPickerIsClosedBeforeTyping() {
        let f = fixture()
        f.monitor.tick()
        f.coordinator.handle([f.failingChecks()])
        f.rig.pane = """
            ■ You’ve hit your usage limit. Try again at 6:06 PM.

              Approaching rate limits
              Switch to gpt-6-luna for lower credit usage?

            › 1. Switch to gpt-6-luna
              2. Keep current model
              3. Keep current model (never show again)

              enter select · esc back
            """
        f.rig.now = Self.reset.addingTimeInterval(30)
        f.monitor.tick()
        #expect(f.rig.keys == [["Escape"]])
        #expect(f.rig.delivered.isEmpty)

        f.rig.pane = "› Ask Codex to do anything"
        f.monitor.tick()
        #expect(f.rig.delivered.count == 1)
    }

    @Test func withoutAResetTimeHeldPromptsProbeOnABackoff() {
        let f = fixture()
        f.rig.rollout = Self.turn(
            "t1", startedAt: "2026-12-02T19:49:17Z", endedAt: "2026-12-02T19:49:18Z", limitResetsAt: 0)
        f.monitor.tick()
        #expect(f.state.usageLimit != nil)
        #expect(f.state.usageLimit?.resetsAt == nil)
        f.coordinator.handle([f.failingChecks()])

        // Inside the first backoff step: nothing goes out, however often it ticks.
        for minute in [1, 2, 4] {
            f.rig.now = Self.iso("2026-12-02T19:49:18Z").addingTimeInterval(TimeInterval(minute * 60))
            f.monitor.tick()
        }
        #expect(f.rig.delivered.isEmpty)

        // 5 minutes in: one probe.
        f.rig.now = Self.iso("2026-12-02T19:54:30Z")
        f.monitor.tick()
        #expect(f.rig.delivered.count == 1)

        // Review of #1581: the probe hits the limit again. It's held, and the
        // backoff moves on instead of restarting: the next probe is 15 minutes
        // after the first limit, not 5 after this one. A tick while the probe's
        // turn runs (the rollout shows it started) doesn't reset it either.
        f.rig.rollout += "\n" + #"{"timestamp":"2026-12-02T19:54:31Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}"#
        f.rig.now = Self.iso("2026-12-02T19:54:31Z")
        f.monitor.tick()
        f.rig.rollout += "\n" + Self.turn(
            "t2", startedAt: "2026-12-02T19:54:31Z", endedAt: "2026-12-02T19:54:32Z", limitResetsAt: 0)
        f.rig.now = Self.iso("2026-12-02T19:54:40Z")
        f.monitor.tick()
        #expect(f.coordinator.held[f.session.id]?.count == 1)
        #expect(f.state.usageLimit != nil)
        for minute in ["19:59:40", "20:04:00"] {
            f.rig.now = Self.iso("2026-12-02T\(minute)Z")
            f.monitor.tick()
        }
        #expect(f.rig.delivered.count == 1)
        f.rig.now = Self.iso("2026-12-02T20:04:20Z")
        f.monitor.tick()
        #expect(f.rig.delivered.count == 2)

        // It fails again: the next step is 35 minutes after the first limit.
        f.rig.rollout += "\n" + Self.turn(
            "t3", startedAt: "2026-12-02T20:04:21Z", endedAt: "2026-12-02T20:04:22Z", limitResetsAt: 0)
        f.rig.now = Self.iso("2026-12-02T20:04:30Z")
        f.monitor.tick()
        f.rig.now = Self.iso("2026-12-02T20:24:00Z")
        f.monitor.tick()
        #expect(f.rig.delivered.count == 2)
        f.rig.now = Self.iso("2026-12-02T20:24:20Z")
        f.monitor.tick()
        #expect(f.rig.delivered.count == 3)
    }

    @Test func probeScheduleBacksOffThenSettlesHourly() {
        let f = fixture()
        let limit = AgentUsageLimit(detectedAt: Self.iso("2026-12-02T12:00:00Z"), source: .transcript)
        #expect(!f.monitor.probeDue(sessionID: f.session.id, limit: limit, now: Self.iso("2026-12-02T12:04:59Z")))
        #expect(f.monitor.probeDue(sessionID: f.session.id, limit: limit, now: Self.iso("2026-12-02T12:05:00Z")))
    }

    @Test func manualQuickActionIsHeldToo() {
        let f = fixture()
        f.appState.links[f.session.id] = [SessionLink(
            sessionID: f.session.id, label: "PR #1",
            url: "https://github.com/corveil/crow/pull/1", linkType: .pr)]
        f.monitor.tick()
        let result = f.coordinator.dispatchManual(action: .fixConflicts, sessionID: f.session.id)
        #expect(result == .heldForUsageLimit)
        #expect(result.skipReason?.contains("usage limit") == true)
        #expect(f.rig.delivered.isEmpty)
    }

    @Test func promptsGoStraightThroughWhenNotLimited() {
        let f = fixture()
        f.rig.rollout = Self.turn("t0", startedAt: "2026-12-02T19:40:00Z", endedAt: "2026-12-02T19:41:00Z")
        f.monitor.tick()
        f.coordinator.handle([f.failingChecks()])
        #expect(f.rig.delivered.count == 1)
        #expect(!f.coordinator.hasHeldPrompts(sessionID: f.session.id))
    }
}
