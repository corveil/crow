import Foundation
import Testing
import CrowCore
@testable import CrowCodex

/// CROW-1541: Codex's usage-limit stop, read from the rollout (structured)
/// and, as a fallback, from the pane. Rollout lines and screens are captured
/// from codex-cli 0.166.0 in a scratch `CODEX_HOME` against a local server
/// that answers with Codex's own 429 `usage_limit_reached` (paths replaced,
/// `turn_attribution` dropped). Clocks are fixed, never `Date()`.
@Suite("CodexUsageLimit")
struct CodexUsageLimitTests {

    static let newYork = TimeZone(identifier: "America/New_York")!

    // MARK: Fixtures

    static let turnStarted = #"{"timestamp":"2026-12-02T19:49:17.896Z","ordinal":1,"type":"event_msg","payload":{"type":"task_started","turn_id":"01a2384d-e1ad-79b2-8aef-d774e3f8f3cc","root_turn_id":"01a2384d-e1ad-79b2-8aef-d774e3f8f3cc","started_at":1796240957,"model_context_window":258400,"collaboration_mode_kind":"default"}}"#
    static let tokenCount = #"{"timestamp":"2026-12-02T19:49:18.146Z","ordinal":9,"type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"codex","limit_name":null,"primary":{"used_percent":100.0,"window_minutes":300,"resets_at":1796252767},"secondary":{"used_percent":42.0,"window_minutes":10080,"resets_at":1796339167},"credits":null,"individual_limit":null,"spend_control_reached":null,"plan_type":null,"rate_limit_reached_type":null}}}"#
    static let limitComplete = #"{"timestamp":"2026-12-02T19:49:18.152Z","ordinal":10,"type":"event_msg","payload":{"type":"task_complete","root_turn_id":"01a2384d-e1ad-79b2-8aef-d774e3f8f3cc","turn_id":"01a2384d-e1ad-79b2-8aef-d774e3f8f3cc","last_agent_message":null,"error":{"message":"You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again at 6:06 PM.","codex_error_info":"usage_limit_exceeded"},"started_at":1796240957,"completed_at":1796240958,"duration_ms":279}}"#
    static let nextTurnStarted = #"{"timestamp":"2026-12-02T19:55:00.000Z","ordinal":15,"type":"event_msg","payload":{"type":"task_started","turn_id":"01a2384e-780c-76b1-bcd3-02e573eb7ed4","started_at":1796241300}}"#
    static let okComplete = #"{"timestamp":"2026-12-02T19:56:00.000Z","ordinal":30,"type":"event_msg","payload":{"type":"task_complete","turn_id":"01a2384e-780c-76b1-bcd3-02e573eb7ed4","last_agent_message":"Done.","started_at":1796241300,"completed_at":1796241360}}"#
    /// A real 401 failure from an operator rollout: an error that is not the
    /// usage limit, with an object-shaped `codex_error_info`.
    static let authFailure = #"{"timestamp":"2026-10-08T17:33:11.708Z","ordinal":11,"type":"event_msg","payload":{"type":"task_complete","turn_id":"t-401","last_agent_message":null,"error":{"message":"unexpected status 401 Unauthorized","codex_error_info":{"http_connection_failed":{"http_status_code":401}}}}}"#

    // MARK: Rollout

    @Test func limitedTurnTakesTheExhaustedWindowsResetTime() throws {
        let tail = [Self.turnStarted, Self.tokenCount, Self.limitComplete].joined(separator: "\n")
        let state = CodexUsageLimit.rolloutState(tail: tail, timeZone: Self.newYork)
        let limit = try #require(state.usageLimit)
        #expect(limit.source == .transcript)
        #expect(limit.turnID == "01a2384d-e1ad-79b2-8aef-d774e3f8f3cc")
        // primary is at 100% → its `resets_at`, not the 42% secondary's.
        #expect(limit.resetsAt == Date(timeIntervalSince1970: 1796252767))
        #expect(limit.message?.hasPrefix("You’ve hit your usage limit.") == true)
        #expect(limit.detectedAt == ISO8601DateFormatter.fractional.date(from: "2026-12-02T19:49:18.152Z"))
    }

    @Test func withoutRateLimitsTheMessagesTimeIsUsed() throws {
        // No `token_count`: 6:06 PM New York on the error's day (19:49Z is
        // 2:49 PM there), i.e. 23:06Z.
        let tail = [Self.turnStarted, Self.limitComplete].joined(separator: "\n")
        let limit = try #require(CodexUsageLimit.rolloutState(tail: tail, timeZone: Self.newYork).usageLimit)
        #expect(limit.resetsAt == ISO8601DateFormatter().date(from: "2026-12-02T23:06:00Z"))
    }

    @Test func aLaterTurnMeansTheAgentIsRunningAgain() {
        let tail = [Self.turnStarted, Self.tokenCount, Self.limitComplete, Self.nextTurnStarted]
            .joined(separator: "\n")
        let state = CodexUsageLimit.rolloutState(tail: tail)
        #expect(state.phase == .active)
        #expect(state.turnStartedAt == ISO8601DateFormatter().date(from: "2026-12-02T19:55:00Z"))
    }

    @Test func aLaterSuccessfulTurnIsCompleted() {
        let tail = [Self.limitComplete, Self.nextTurnStarted, Self.okComplete].joined(separator: "\n")
        #expect(CodexUsageLimit.rolloutState(tail: tail).phase == .completed)
    }

    @Test func otherErrorsAreNotTheUsageLimit() {
        #expect(CodexUsageLimit.rolloutState(tail: Self.authFailure).phase == .completed)
    }

    @Test func objectShapedErrorInfoIsRecognized() {
        #expect(CodexUsageLimit.isUsageLimitError("usage_limit_exceeded"))
        #expect(CodexUsageLimit.isUsageLimitError(["usage_limit_exceeded": [:] as [String: Any]]))
        #expect(!CodexUsageLimit.isUsageLimitError("rate_limit_exceeded"))
        #expect(!CodexUsageLimit.isUsageLimitError(nil))
    }

    @Test func aTailThatStartsMidLineSkipsTheFragment() {
        let fragment = String(Self.tokenCount.suffix(80))
        let tail = [fragment, Self.limitComplete].joined(separator: "\n")
        #expect(CodexUsageLimit.rolloutState(tail: tail).usageLimit != nil)
    }

    @Test func discussingTheLimitInAMessageIsNotTheLimit() {
        // The agent quoting the banner, and the operator pasting this ticket,
        // are response items and user messages, never a `task_complete` error.
        let agent = #"{"timestamp":"2026-12-02T19:56:00.000Z","type":"event_msg","payload":{"type":"agent_message","message":"Codex says: You've hit your usage limit. Try again at 12:19 PM. usage_limit_exceeded"}}"#
        let tail = [Self.nextTurnStarted, agent, Self.okComplete].joined(separator: "\n")
        #expect(CodexUsageLimit.rolloutState(tail: tail).usageLimit == nil)
    }

    @Test func emptyTailIsUnknown() {
        #expect(CodexUsageLimit.rolloutState(tail: "").phase == .unknown)
    }

    // MARK: Reset time

    /// 2026-12-02 14:49 in New York.
    static let afternoon = ISO8601DateFormatter().date(from: "2026-12-02T19:49:00Z")!

    @Test func bareTimeLaterTodayIsToday() {
        let date = CodexUsageLimit.resetTime(
            inMessage: "You've hit your usage limit. Try again at 6:06 PM.",
            reference: Self.afternoon, timeZone: Self.newYork)
        #expect(date == ISO8601DateFormatter().date(from: "2026-12-02T23:06:00Z"))
    }

    @Test func bareTimeAlreadyPastRollsToTomorrow() {
        let date = CodexUsageLimit.resetTime(
            inMessage: "… or try again at 12:19 PM.", reference: Self.afternoon, timeZone: Self.newYork)
        #expect(date == ISO8601DateFormatter().date(from: "2026-12-03T17:19:00Z"))
    }

    @Test func midnightAndNoonUseTheTwelveHourClock() {
        let midnight = CodexUsageLimit.resetTime(
            inMessage: "try again at 12:05 AM.", reference: Self.afternoon, timeZone: Self.newYork)
        #expect(midnight == ISO8601DateFormatter().date(from: "2026-12-03T05:05:00Z"))
    }

    @Test func datedTimeIsTakenAsWritten() {
        let date = CodexUsageLimit.resetTime(
            inMessage: "You've hit your usage limit. Try again at Dec 3rd, 2026 6:06 PM.",
            reference: Self.afternoon, timeZone: Self.newYork)
        #expect(date == ISO8601DateFormatter().date(from: "2026-12-03T23:06:00Z"))
    }

    @Test func wrappedPaneTextStillParses() {
        let date = CodexUsageLimit.resetTime(
            inMessage: "purchase more credits or try again\nat 6:06 PM.",
            reference: Self.afternoon, timeZone: Self.newYork)
        #expect(date == ISO8601DateFormatter().date(from: "2026-12-02T23:06:00Z"))
    }

    @Test(arguments: [
        "You've hit your usage limit. Try again later.",
        "You've hit your usage limit. Upgrade to Plus to continue using Codex.",
        "try again at soon.",
        "try again at 25:00 PM.",
        "try again at Smarch 3rd, 2026 6:06 PM.",
    ])
    func unparseableTimeIsNil(_ message: String) {
        #expect(CodexUsageLimit.resetTime(
            inMessage: message, reference: Self.afternoon, timeZone: Self.newYork) == nil)
    }

    // MARK: Pane

    /// The pane after a usage-limit turn, verbatim from 0.166.0 at 160×45
    /// (blank padding rows trimmed).
    static let limitedPane = """

          >_ OpenAI Codex (v0.166.0)
             /work/proj


        › Please explain why your usage limits matter


        ■ You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again
        at 6:06 PM.




                                                                                                                ⚠ 5h limit: only <1% left · resets at 6:06 PM · /status

        › Ask Codex to do anything

          GPT-6-Luna medium Fast · /work/proj
          ? for shortcuts                                                                                                                     ⚠ 2 warnings · f2 to view
        """

    /// The first limit of a session also opens the rate-limit picker.
    static let pickerPane = """
        › Please explain why your usage limits matter


        ■ You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again
        at 6:06 PM.

          Approaching rate limits
          Switch to gpt-6-luna for lower credit usage?

        › 1. Switch to gpt-6-luna                   Fast and affordable model for easier tasks.
          2. Keep current model
          3. Keep current model (never show again)  Hide future rate limit reminders about switching models

          enter select · esc back
        """

    @Test func bannerAboveTheComposerIsTheLimit() throws {
        let limit = try #require(CodexUsageLimit.paneLimit(
            screen: Self.limitedPane, observedAt: Self.afternoon, timeZone: Self.newYork))
        #expect(limit.source == .pane)
        #expect(limit.resetsAt == ISO8601DateFormatter().date(from: "2026-12-02T23:06:00Z"))
        #expect(limit.message?.hasSuffix("or try again at 6:06 PM.") == true)
    }

    @Test func bannerAboveThePickerIsTheLimit() {
        #expect(CodexUsageLimit.paneLimit(screen: Self.pickerPane, observedAt: Self.afternoon) != nil)
        #expect(CodexUsageLimit.isRateLimitPicker(screen: Self.pickerPane))
        #expect(!CodexUsageLimit.isRateLimitPicker(screen: Self.limitedPane))
    }

    @Test func aLaterTurnAfterTheBannerIsNotTheLimit() {
        let screen = """
            ■ You’ve hit your usage limit. Try again at 6:06 PM.

            › Crow detected failing CI checks on PR #1.

            • Looking at the failing checks now.

            › Ask Codex to do anything
            """
        #expect(CodexUsageLimit.paneLimit(screen: screen, observedAt: Self.afternoon) == nil)
    }

    @Test func aRunningTurnAfterTheBannerIsNotTheLimit() {
        let screen = """
            ■ You’ve hit your usage limit. Try again at 6:06 PM.

            › Crow detected failing CI checks on PR #1.

            › Ask Codex to do anything
            """
        #expect(CodexUsageLimit.paneLimit(screen: screen, observedAt: Self.afternoon) == nil)
    }

    /// Operator note: a session that is only *discussing* usage limits, such
    /// as this ticket's own text pasted as a prompt or quoted by the agent,
    /// must not flip to the usage-limit state.
    @Test func conversationAboutUsageLimitsIsNotTheLimit() {
        let screen = """
            › Codex usage limit shows the card as Done. When Codex hits its usage limit ("You've hit your usage limit … try again at 12:19 PM"):
              ■ You’ve hit your usage limit. Try again at 12:19 PM.

            • The banner reads "■ You’ve hit your usage limit. Try again at 12:19 PM." and Crow
              should detect it. You've hit your usage limit is the anchor text.
              ■ You’ve hit your usage limit. Try again at 12:19 PM.

            › Ask Codex to do anything

              gpt-6.1-sol default · /work/proj
            """
        #expect(CodexUsageLimit.paneLimit(screen: screen, observedAt: Self.afternoon) == nil)
    }

    @Test func aPlainMentionWithoutTheGlyphIsNotTheLimit() {
        let screen = """
            You’ve hit your usage limit. Try again at 6:06 PM.

            › Ask Codex to do anything
            """
        #expect(CodexUsageLimit.paneLimit(screen: screen, observedAt: Self.afternoon) == nil)
    }

    @Test func tryAgainLaterHasNoResetTime() throws {
        let screen = """
            ■ You’ve hit your usage limit. Try again later.

            › Ask Codex to do anything
            """
        let limit = try #require(CodexUsageLimit.paneLimit(screen: screen, observedAt: Self.afternoon))
        #expect(limit.resetsAt == nil)
    }
}

extension ISO8601DateFormatter {
    static var fractional: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }
}
