import Foundation
import Testing
@testable import CrowCore

/// The pure rules of crow#1816: which agent reviews a PR, what a
/// round is told about itself, and when a growing diff stops the loop.
@Suite("Cross-model review and review rounds")
struct ReviewRoundsTests {

    // MARK: - Who asked

    @Test func onlyTheOperatorResetsTheGrowthBaseline() {
        #expect(ReviewKickoffOrigin.operator.resetsGrowthBaseline)
        #expect(!ReviewKickoffOrigin.requested.resetsGrowthBaseline)
        #expect(!ReviewKickoffOrigin.selfReview.resetsGrowthBaseline)
        #expect(!ReviewKickoffOrigin.mcp.resetsGrowthBaseline)
        #expect(!ReviewKickoffOrigin.agent.resetsGrowthBaseline)
    }

    /// crow#1916: only a work, review or job session's `start-review` is an
    /// agent's. A Manager's, one with no session, and a stale id are the
    /// operator's.
    @Test func theCallerDecidesTheOrigin() {
        let manager = Session(name: "Manager 2", kind: .manager)
        let agents = [SessionKind.work, .review, .job].map { Session(name: "s", kind: $0) }
        let all = agents + [manager]
        for session in agents {
            #expect(ReviewKickoffOrigin.forCaller(session.id, sessions: all) == .agent)
        }
        for caller in [manager.id, nil, UUID()] {
            #expect(ReviewKickoffOrigin.forCaller(caller, sessions: all) == .operator)
        }
    }

    // MARK: - What Crow says

    @Test func roundArgumentsRenderWhatCrowKnows() {
        let full = ReviewRoundArguments(
            round: 2, diffLines: 190, baseline: ReviewDiffBaseline(round: 1, lines: 120), growthStop: true)
        #expect(full.rendered == "--round 2 --diff 190 --baseline 120@1 --growth-stop")
        let bare = ReviewRoundArguments(round: 1, diffLines: nil, baseline: nil, growthStop: false)
        #expect(bare.rendered == "--round 1")
    }

    // MARK: - The growth stop (crow#1816)

    @Test func growthStopNeedsMoreThanAQuarterAndFortyLines() {
        let base = ReviewDiffBaseline(round: 1, lines: 120)
        // +30 lines is +25%: not more than a quarter, and under 40.
        #expect(!ReviewGrowth.isStop(lines: 150, baseline: base, round: 2))
        // +40 lines is +33%: both.
        #expect(ReviewGrowth.isStop(lines: 160, baseline: base, round: 2))
        // A big PR: +40 lines of 1000 is 4%.
        #expect(!ReviewGrowth.isStop(lines: 1040, baseline: ReviewDiffBaseline(round: 1, lines: 1000), round: 2))
        // A tiny PR: +39 lines is far over 25%, but under 40.
        #expect(!ReviewGrowth.isStop(lines: 49, baseline: ReviewDiffBaseline(round: 1, lines: 10), round: 3))
        // Shrinking never stops.
        #expect(!ReviewGrowth.isStop(lines: 20, baseline: base, round: 2))
    }

    /// The round the baseline was measured in has nothing to compare with.
    @Test func growthStopNeverFiresInTheBaselinesOwnRound() {
        #expect(!ReviewGrowth.isStop(lines: 500, baseline: ReviewDiffBaseline(round: 2, lines: 100), round: 2))
    }

    @Test func roundArgumentsFromTheLedgerTakeTheBaselineFromRoundOne() {
        let ledger = ReviewRoundLedger(started: 1, baseline: ReviewDiffBaseline(round: 1, lines: 120))
        for origin in [ReviewKickoffOrigin.requested, .selfReview, .mcp] {
            let args = ReviewRoundArguments(round: 2, diffLines: 200, ledger: ledger, origin: origin)
            #expect(args.baseline == ReviewDiffBaseline(round: 1, lines: 120))
            #expect(args.growthStop)
            #expect(!args.replacesBaseline)
        }
        // No ledger yet: this round is the baseline, and nothing stops.
        let first = ReviewRoundArguments(round: 1, diffLines: 200, ledger: nil, origin: .requested)
        #expect(first.baseline == ReviewDiffBaseline(round: 1, lines: 200))
        #expect(!first.growthStop)
        #expect(!first.replacesBaseline)
    }

    /// A round the operator starts is the way past a growth stop: its own
    /// size is the new baseline, so it never stops, and it says to replace
    /// the ledger's.
    @Test func operatorRoundMeasuresFromItsOwnSize() {
        let ledger = ReviewRoundLedger(started: 3, baseline: ReviewDiffBaseline(round: 1, lines: 120))
        let args = ReviewRoundArguments(round: 4, diffLines: 400, ledger: ledger, origin: .operator)
        #expect(args.baseline == ReviewDiffBaseline(round: 4, lines: 400))
        #expect(!args.growthStop)
        #expect(args.replacesBaseline)
        #expect(args.rendered == "--round 4 --diff 400 --baseline 400@4")
        // With no size from GitHub there is nothing to re-baseline at: the
        // ledger's stands, and with no size the stop can't fire either.
        let unmeasured = ReviewRoundArguments(round: 4, diffLines: nil, ledger: ledger, origin: .operator)
        #expect(unmeasured.baseline == ReviewDiffBaseline(round: 1, lines: 120))
        #expect(!unmeasured.growthStop)
        #expect(!unmeasured.replacesBaseline)
    }

    @Test func baselineTokenRoundTrips() {
        let base = ReviewDiffBaseline(round: 1, lines: 120)
        #expect(base.token == "120@1")
        #expect(ReviewDiffBaseline(token: "120@1") == base)
        for bad in ["120", "@1", "120@", "120@0", "-1@1", "a@b", "1@2@3", ""] {
            #expect(ReviewDiffBaseline(token: bad) == nil, "\(bad)")
        }
    }

    /// The copies of a PR's ledger merge to the most rounds and otherwise
    /// the newest copy, so a stale copy can't bring back a baseline an
    /// operator round replaced.
    @Test func ledgerCopiesMerge() {
        let earlier = Date(timeIntervalSince1970: 1_000)
        let later = Date(timeIntervalSince1970: 2_000)
        let stale = ReviewRoundLedger(
            started: 5, baseline: ReviewDiffBaseline(round: 1, lines: 120), updatedAt: earlier)
        let newest = ReviewRoundLedger(
            started: 4, baseline: ReviewDiffBaseline(round: 4, lines: 300), updatedAt: later)
        let merged = ReviewRoundLedger(
            started: 5, baseline: ReviewDiffBaseline(round: 4, lines: 300), updatedAt: later)
        #expect(stale.merging(newest) == merged)
        #expect(newest.merging(stale) == merged)
        // A copy with no date counts as the older; the newer fills in
        // nothing it lacks from it.
        let undated = ReviewRoundLedger(started: 1, baseline: ReviewDiffBaseline(round: 1, lines: 9))
        let dated = ReviewRoundLedger(started: 2, updatedAt: later)
        #expect(undated.merging(dated) == ReviewRoundLedger(
            started: 2, baseline: ReviewDiffBaseline(round: 1, lines: 9), updatedAt: later))
    }

    /// The store's per-PR map keeps a PR for 90 days after Crow last wrote
    /// it, and keeps an undated entry.
    @Test func prunedDropsLedgersPastTheRetention() {
        let now = Date(timeIntervalSince1970: 100_000_000)
        let day: TimeInterval = 24 * 60 * 60
        let map = [
            "recent": ReviewRoundLedger(started: 1, updatedAt: now.addingTimeInterval(-89 * day)),
            "edge": ReviewRoundLedger(started: 1, updatedAt: now.addingTimeInterval(-ReviewRoundLedger.retention)),
            "old": ReviewRoundLedger(started: 1, updatedAt: now.addingTimeInterval(-91 * day)),
            "undated": ReviewRoundLedger(started: 1),
        ]
        #expect(Set(ReviewRoundLedger.pruned(map, now: now).keys) == ["recent", "edge", "undated"])
        #expect(ReviewRoundLedger.retention == 90 * day)
    }

    // MARK: - Cross-model choice

    @Test func counterpartsAreClaudeCodeAndCodex() {
        #expect(CrossModelReview.counterpart(of: .claudeCode) == .codex)
        #expect(CrossModelReview.counterpart(of: .codex) == .claudeCode)
        #expect(CrossModelReview.counterpart(of: .cursor) == nil)
    }

    @Test func enabledPicksTheOtherFamily() {
        #expect(CrossModelReview.reviewAgent(configured: .claudeCode, author: .claudeCode, enabled: true) == .codex)
        #expect(CrossModelReview.reviewAgent(configured: .claudeCode, author: .codex, enabled: true) == .claudeCode)
    }

    @Test func offNoOwnerOrNoCounterpartKeepsTheConfiguredAgent() {
        #expect(CrossModelReview.reviewAgent(configured: .claudeCode, author: .claudeCode, enabled: false) == .claudeCode)
        #expect(CrossModelReview.reviewAgent(configured: .cursor, author: nil, enabled: true) == .cursor)
        #expect(CrossModelReview.reviewAgent(configured: .claudeCode, author: .grok, enabled: true) == .claudeCode)
    }

    // MARK: - Persistence

    @Test func workspaceCrossModelReviewRoundTrips() throws {
        let config = AppConfig(workspaces: [WorkspaceInfo(name: "rm", crossModelReview: true)])
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.workspaces[0].crossModelReview)
        // The key is written, so a save can't drop it (CROW-809's failure mode).
        #expect(String(data: data, encoding: .utf8)?.contains("\"crossModelReview\"") == true)
    }

    /// Every config written before crow#1816 lacks the key: it decodes off.
    @Test func workspaceCrossModelReviewDefaultsOffWhenKeyMissing() throws {
        let json = """
        {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "rm", "provider": "github", "cli": "gh",
          "alwaysInclude": ["acme/app"], "autoReviewRepos": [], "excludeReviewRepos": []}]}
        """.data(using: .utf8)!
        let config = try JSONDecoder().decode(AppConfig.self, from: json)
        #expect(config.workspaces[0].crossModelReview == false)
    }

    /// A hand-edited wrong-typed value reads as off instead of failing the
    /// whole config.
    @Test func workspaceCrossModelReviewWrongTypeReadsOff() throws {
        let json = """
        {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "rm", "provider": "github", "cli": "gh",
          "crossModelReview": "yes"}]}
        """.data(using: .utf8)!
        let config = try JSONDecoder().decode(AppConfig.self, from: json)
        #expect(config.workspaces[0].crossModelReview == false)
    }

    /// crow#1896: off when missing or wrong-typed, and kept through a save.
    @Test func workspaceHoldMergeForSelfReviewDecodesOffAndRoundTrips() throws {
        for extra in ["", #", "holdMergeForSelfReview": "yes""#] {
            let json = #"{"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "rm", "#
                + #""provider": "github", "cli": "gh", "selfReviewRepos": ["acme/app"]\#(extra)}]}"#
            let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
            #expect(config.workspaces[0].holdMergeForSelfReview == false)
            #expect(!config.holdsMergeForSelfReview(repoSlug: "acme/app"))
        }
        let on = AppConfig(workspaces: [
            WorkspaceInfo(name: "rm", selfReviewRepos: ["acme/*"], holdMergeForSelfReview: true),
            WorkspaceInfo(name: "other", selfReviewRepos: ["beta/app"]),
        ])
        let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(on))
        #expect(decoded.holdsMergeForSelfReview(repoSlug: "Acme/app"))
        #expect(!decoded.holdsMergeForSelfReview(repoSlug: "beta/app"))
        #expect(!decoded.holdsMergeForSelfReview(repoSlug: ""))
    }

    @Test func linkLedgerRoundTripsAndOlderLinksDecodeWithout() throws {
        let link = SessionLink(
            sessionID: UUID(), label: "PR #9", url: "https://github.com/acme/app/pull/9", linkType: .pr,
            reviewRounds: ReviewRoundLedger(started: 2))
        let decoded = try JSONDecoder().decode(SessionLink.self, from: JSONEncoder().encode(link))
        #expect(decoded.reviewRounds == ReviewRoundLedger(started: 2))

        let legacy = """
        {"id": "00000000-0000-0000-0000-000000000009", "sessionID": "00000000-0000-0000-0000-000000000001",
         "label": "PR #9", "url": "https://github.com/acme/app/pull/9", "linkType": "pr"}
        """.data(using: .utf8)!
        #expect(try JSONDecoder().decode(SessionLink.self, from: legacy).reviewRounds == nil)
    }

    /// A ledger written before the baseline and its date existed still
    /// decodes. So does one that still has crow#1917's removed
    /// `spentNoticeBudget`: it keeps its count and baseline, and the next save
    /// drops the key.
    @Test func olderLedgersDecode() throws {
        #expect(try JSONDecoder().decode(ReviewRoundLedger.self, from: Data(#"{"started": 2}"#.utf8))
            == ReviewRoundLedger(started: 2))
        let budgeted = #"{"started": 4, "spentNoticeBudget": 3, "baseline": {"round": 1, "lines": 120}}"#
        let decoded = try JSONDecoder().decode(ReviewRoundLedger.self, from: Data(budgeted.utf8))
        #expect(decoded == ReviewRoundLedger(started: 4, baseline: ReviewDiffBaseline(round: 1, lines: 120)))
        #expect(!String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self).contains("spentNotice"))
        let full = ReviewRoundLedger(
            started: 1, baseline: ReviewDiffBaseline(round: 1, lines: 120),
            updatedAt: Date(timeIntervalSince1970: 1_000_000))
        #expect(try JSONDecoder().decode(ReviewRoundLedger.self, from: JSONEncoder().encode(full)) == full)
    }

    /// crow#1917 removed the round budget (and crow#1914 its high-risk one). A
    /// config that still sets the keys, to any value, loads with them ignored,
    /// and the next save drops them.
    @Test(arguments: ["2", "21", "true", "\"two\"", "null"])
    func removedBudgetKeysAreIgnored(value: String) throws {
        let json = """
        {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "rm", "provider": "github", "cli": "gh",
          "crossModelReview": true, "reviewRoundBudgetEnabled": \(value), "reviewRoundBudget": \(value),
          "reviewHighRiskRoundBudget": \(value)}]}
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(config.workspaces.map(\.name) == ["rm"])
        #expect(config.workspaces[0].crossModelReview)
        #expect(!String(decoding: try JSONEncoder().encode(config), as: UTF8.self).contains("RoundBudget"))
    }
}
