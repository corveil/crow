import Foundation
import Testing
@testable import CrowCore

/// crow#1812: the Scorecard's Attention block. A merged session PR is the
/// unit, bucketed by the ISO week Crow saw it merge; only sessions Crow saw
/// from their kickoff on the SDK runtime are measured.
@Suite("Attention scorecard (crow#1812)")
struct AttentionScorecardTests {
    static var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    /// Wednesday 2026-12-16 12:00 UTC; its ISO week starts Monday 2026-12-14.
    static let now = Date(timeIntervalSince1970: 1_797_422_400)
    static let day: TimeInterval = 86_400
    static let kickoff = Date(timeIntervalSince1970: 1_796_000_000)

    static func session(
        touches: Int = 0, waits: [Double] = [], runtime: AgentRuntime = .sdk, kind: SessionKind = .work,
        measured: Bool = true
    ) -> Session {
        var record = SessionAttention(kickoffAt: measured ? kickoff : nil)
        for _ in 0..<touches { record.addTouch(.message(.steer), viaMCP: false, at: kickoff) }
        for (i, wait) in waits.enumerated() {
            record.openAsk("r\(i)", at: kickoff)
            record.resolveAsk("r\(i)", at: kickoff.addingTimeInterval(wait))
        }
        var session = Session(name: "s", kind: kind, agentRuntime: runtime)
        session.attention = record
        return session
    }

    static func merged(_ sessions: [UUID], at date: Date, url: String = UUID().uuidString) -> PRSessionAttribution {
        PRSessionAttribution(
            prURL: url, repoNameWithOwner: "o/r", prNumber: 1, sessionIDs: sessions, state: "MERGED",
            mergedAt: date, firstSeenAt: date, updatedAt: date)
    }

    static func build(
        _ attributions: [PRSessionAttribution], sessions: [Session] = [],
        snapshots: [SessionAttentionSnapshot] = []
    ) -> AttentionScorecard {
        AttentionScorecard.build(
            attributions: attributions, snapshots: snapshots, sessions: sessions, now: now, calendar: utc)
    }

    @Test("This week and the four before it, oldest first; the last row is this week")
    func weekWindow() {
        let card = Self.build([])
        #expect(card.weeks.count == 5)
        #expect(card.weeks.last?.weekStart == "2026-12-14")
        #expect(card.weeks.first?.weekStart == "2026-11-16")
        #expect(card.currentWeek?.weekStartMillis == 1_797_206_400_000)
    }

    @Test("A week with no merges says so, with null rates rather than zeros")
    func noMerges() throws {
        let card = Self.build([])
        let week = try #require(card.currentWeek)
        #expect(week.noMerges)
        #expect(week.merged == 0)
        #expect(week.untouchedShare == nil)
        #expect(week.touchesPerMergedPRMedian == nil)
        #expect(week.touchesPerMergedPRMean == nil)
        #expect(week.needsYouWaitP50Seconds == nil)
        #expect(week.needsYouWaitP90Seconds == nil)
        #expect(card.baseline.weeksAvailable == 0)
        #expect(card.baseline.untouchedShare == nil)
    }

    @Test("Untouched share, touches per merged PR and the needs-you waits")
    func currentWeekRates() throws {
        let a = Self.session(touches: 0)
        let b = Self.session(touches: 2, waits: [10, 30])
        let c = Self.session(touches: 5, waits: [100])
        let monday = Self.now.addingTimeInterval(-2 * Self.day)
        let card = Self.build(
            [Self.merged([a.id], at: monday), Self.merged([b.id], at: monday), Self.merged([c.id], at: Self.now)],
            sessions: [a, b, c])
        let week = try #require(card.currentWeek)
        #expect(!week.noMerges)
        #expect(week.merged == 3)
        #expect(week.mergedUntouched == 1)
        #expect(week.untouchedShare == 1.0 / 3.0)
        #expect(week.touchesPerMergedPRMedian == 2)
        #expect(week.touchesPerMergedPRMean == 7.0 / 3.0)
        #expect(week.asks == 3)
        #expect(week.needsYouWaitP50Seconds == 30)
        // Linear between the closest ranks: 30 + (100 - 30) × 0.8.
        #expect(abs((week.needsYouWaitP90Seconds ?? 0) - 86) < 1e-9)
    }

    @Test("A PR's touches add up its measured sessions'; unmeasured ones count as not measured")
    func measuredSessionsOnly() throws {
        let coder = Self.session(touches: 1)
        let helper = Self.session(touches: 2)
        let terminal = Self.session(touches: 9, runtime: .terminal)
        let unseen = Self.session(touches: 9, measured: false)
        let manager = Self.session(touches: 9, kind: .manager)
        let card = Self.build(
            [
                Self.merged([coder.id, helper.id, terminal.id], at: Self.now),
                Self.merged([terminal.id], at: Self.now),
                Self.merged([unseen.id], at: Self.now),
                Self.merged([manager.id], at: Self.now),
                Self.merged([UUID()], at: Self.now),
            ],
            sessions: [coder, helper, terminal, unseen, manager])
        let week = try #require(card.currentWeek)
        #expect(week.merged == 1)
        #expect(week.touchesPerMergedPRMedian == 3)
        #expect(week.notMeasured == 4)
    }

    @Test("Open and closed PRs, and merges outside the window, are left out")
    func onlyMergedInWindow() throws {
        let s = Self.session()
        var open = Self.merged([s.id], at: Self.now)
        open.state = "OPEN"
        var closed = Self.merged([s.id], at: Self.now)
        closed.state = "CLOSED"
        let old = Self.merged([s.id], at: Self.now.addingTimeInterval(-60 * Self.day))
        let card = Self.build([open, closed, old], sessions: [s])
        #expect(card.weeks.allSatisfy { $0.noMerges })
    }

    @Test("A deleted session is read from its snapshot; a live session's record wins over its snapshot")
    func snapshotsAndLiveRecords() throws {
        let gone = Self.session(touches: 4)
        let goneSnapshot = try #require(SessionAttentionSnapshot(gone, at: Self.now))
        let live = Self.session(touches: 1)
        var stale = try #require(SessionAttentionSnapshot(live, at: Self.now))
        stale.attention = SessionAttention(kickoffAt: Self.kickoff)
        let card = Self.build(
            [Self.merged([gone.id], at: Self.now), Self.merged([live.id], at: Self.now)],
            sessions: [live], snapshots: [goneSnapshot, stale])
        let week = try #require(card.currentWeek)
        #expect(week.merged == 2)
        #expect(week.mergedUntouched == 0, "the live record has a touch; the stale snapshot had none")
        #expect(week.touchesPerMergedPRMean == 2.5)
    }

    @Test("The baseline is the median over the prior weeks with merges; a week with none adds nothing")
    func baseline() throws {
        let untouched = Self.session(touches: 0, waits: [60])
        let once = Self.session(touches: 1, waits: [120])
        let thrice = Self.session(touches: 3, waits: [600])
        let week1 = Self.now.addingTimeInterval(-7 * Self.day)
        let week3 = Self.now.addingTimeInterval(-21 * Self.day)
        let week4 = Self.now.addingTimeInterval(-28 * Self.day)
        let card = Self.build(
            [
                Self.merged([untouched.id], at: week1),
                Self.merged([once.id], at: week3),
                Self.merged([thrice.id], at: week4),
            ],
            sessions: [untouched, once, thrice])
        #expect(card.weeks[2].noMerges, "week 2 had no merges")
        #expect(card.currentWeek?.noMerges == true)
        let b = card.baseline
        #expect(b.weeksAvailable == 3)
        #expect(b.untouchedShare == 0, "median of 1, 0, 0")
        #expect(b.touchesPerMergedPRMedian == 1, "median of 0, 1, 3")
        #expect(b.needsYouWaitP50Seconds == 120)
    }

    @Test("Every row key is written, nulls included, with snake_case names")
    func wireShape() throws {
        let card = Self.build([])
        let data = try JSONEncoder().encode(card)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["weeks", "baseline", "coverage"])
        let weeks = try #require(object["weeks"] as? [[String: Any]])
        let row = try #require(weeks.last)
        #expect(Set(row.keys) == [
            "week_start", "week_start_millis", "merged", "merged_untouched", "not_measured", "untouched_share",
            "touches_per_merged_pr_median", "touches_per_merged_pr_mean", "asks", "needs_you_wait_p50_s",
            "needs_you_wait_p90_s", "no_merges",
        ])
        #expect(row["untouched_share"] is NSNull)
        #expect(row["no_merges"] as? Bool == true)
        let baseline = try #require(object["baseline"] as? [String: Any])
        #expect(baseline.keys.contains("touches_per_merged_pr_median"))
        #expect(baseline["needs_you_wait_p90_s"] is NSNull)
        // And it decodes back.
        #expect(try JSONDecoder().decode(AttentionScorecard.self, from: data) == card)
    }

    @Test("The scorecard DTO carries the block when given one")
    func dtoCarriesTheBlock() throws {
        let model = ScorecardModel.build(snapshots: [], now: Self.now, calendar: Self.utc)
        let card = Self.build([])
        let dto = ScorecardDTO(model, telemetryEnabled: false, snapshotCount: 0, attention: card)
        #expect(dto.attention == card)
        #expect(ScorecardDTO(model, telemetryEnabled: false, snapshotCount: 0).attention == nil)
    }

    @Test("Percentiles interpolate between the closest ranks; the 0.5 one is the median")
    func percentiles() {
        #expect(AttentionScorecard.percentile([], 0.5) == nil)
        #expect(AttentionScorecard.percentile([7], 0.9) == 7)
        #expect(AttentionScorecard.percentile([1, 2, 3, 4], 0.5) == 2.5)
        #expect(AttentionScorecard.percentile([10, 0, 5], 0.5) == 5)
        #expect(AttentionScorecard.percentile([0, 10], 0.9) == 9)
    }
}
