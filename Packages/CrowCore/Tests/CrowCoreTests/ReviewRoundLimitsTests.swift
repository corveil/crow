import Foundation
import Testing
@testable import CrowCore

/// Per-workspace review round budgets (crow#1885): how a workspace's
/// `reviewRoundBudget` / `reviewHighRiskRoundBudget` resolve into the limits
/// the gate, the hold and the "budget spent" comment use.
@Suite("Per-workspace review round budgets")
struct ReviewRoundLimitsTests {
    private let workspaceID = "00000000-0000-0000-0000-000000000001"

    // MARK: - Resolution

    @Test func unsetLimitsAreCrowsDefaults() {
        let limits = ReviewRoundBudget.Limits.default
        #expect(limits.standard == 3)
        #expect(limits.highRisk == 5)
        #expect(WorkspaceInfo(name: "rm").reviewRoundLimits == .default)
    }

    @Test func aStandardBudgetAloneKeepsTheDefaultHighRisk() {
        let limits = ReviewRoundBudget.Limits(standard: 2, highRisk: nil)
        #expect(limits.standard == 2)
        #expect(limits.highRisk == 5)
    }

    /// A workspace with only `--review-round-budget 6` gives a
    /// `crow:high-risk` PR 6, not 5.
    @Test func theHighRiskBudgetIsNeverBelowTheStandardOne() {
        let onlyStandard = ReviewRoundBudget.Limits(standard: 6, highRisk: nil)
        #expect(onlyStandard.highRisk == 6)
        #expect(ReviewRoundBudget.budget(labels: ["crow:high-risk"], limits: onlyStandard) == 6)
        let lowerHighRisk = ReviewRoundBudget.Limits(standard: 4, highRisk: 2)
        #expect(lowerHighRisk.highRisk == 4)
    }

    @Test func anExplicitHighRiskBudgetWins() {
        let limits = ReviewRoundBudget.Limits(standard: 2, highRisk: 8)
        #expect(ReviewRoundBudget.budget(labels: [], limits: limits) == 2)
        #expect(ReviewRoundBudget.budget(labels: ["Crow:High-Risk"], limits: limits) == 8)
    }

    @Test func configResolvesLimitsByRepoSlug() {
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "tight", alwaysInclude: ["acme/app"], reviewRoundBudget: 2),
            WorkspaceInfo(name: "loose", autoReviewRepos: ["other/*"], reviewHighRiskRoundBudget: 9),
        ])
        #expect(config.reviewRoundLimits(forRepoSlug: "acme/app") == ReviewRoundBudget.Limits(standard: 2, highRisk: nil))
        #expect(config.reviewRoundLimits(forRepoSlug: "other/lib") == ReviewRoundBudget.Limits(standard: nil, highRisk: 9))
        // A repo no workspace claims keeps 3 / 5.
        #expect(config.reviewRoundLimits(forRepoSlug: "nobody/claims") == .default)
    }

    // MARK: - Gate, hold and comment under a workspace's limits

    /// With `--review-round-budget 2`, a third automatic round is refused.
    @Test func aWorkspaceBudgetOfTwoRefusesTheThirdAutomaticRound() {
        let limits = ReviewRoundBudget.Limits(standard: 2, highRisk: nil)
        #expect(ReviewRoundBudget.gate(started: 1, labels: [], origin: .requested, limits: limits)
            == .start(round: 2, budget: 2))
        #expect(ReviewRoundBudget.gate(started: 2, labels: [], origin: .requested, limits: limits)
            == .spent(started: 2, budget: 2))
        #expect(ReviewRoundBudget.gate(started: 2, labels: [], origin: .selfReview, limits: limits)
            == .spent(started: 2, budget: 2))
        #expect(ReviewRoundBudget.gate(started: 2, labels: [], origin: .mcp, limits: limits)
            == .spent(started: 2, budget: 2))
        // Operator rounds stay unbound.
        #expect(ReviewRoundBudget.gate(started: 2, labels: [], origin: .operator, limits: limits)
            == .start(round: 3, budget: 2))
    }

    @Test func theHoldUsesTheWorkspaceBudget() {
        let limits = ReviewRoundBudget.Limits(standard: 2, highRisk: nil)
        let ledger = ReviewRoundLedger(started: 2, spentNoticeBudget: 2)
        #expect(ReviewRoundBudget.isHeld(ledger: ledger, labels: [], limits: limits))
        // Under the defaults the same ledger still has a round left.
        #expect(!ReviewRoundBudget.isHeld(ledger: ledger, labels: []))
    }

    @Test func theSpentCommentNamesTheWorkspaceBudgets() {
        let url = "https://github.com/acme/app/pull/9"
        let body = ReviewRoundBudget.spentComment(prURL: url, started: 2, budget: 2, highRiskBudget: 7)
        #expect(body.contains("Crow has started 2 review rounds on this pull request, and its budget is 2."))
        #expect(body.contains("gets a budget of 7 when it carries `crow:high-risk`"))
        // The default wording is unchanged.
        #expect(ReviewRoundBudget.spentComment(prURL: url, started: 3, budget: 3)
            .contains("gets a budget of 5 when"))
    }

    // MARK: - Persistence

    @Test func budgetsRoundTripAndAreWritten() throws {
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "rm", reviewRoundBudget: 2, reviewHighRiskRoundBudget: 4),
        ])
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.workspaces[0].reviewRoundBudget == 2)
        #expect(decoded.workspaces[0].reviewHighRiskRoundBudget == 4)
        let text = String(data: data, encoding: .utf8) ?? ""
        #expect(text.contains("\"reviewRoundBudget\""))
        #expect(text.contains("\"reviewHighRiskRoundBudget\""))
    }

    @Test func unsetBudgetsAreNotWritten() throws {
        let data = try JSONEncoder().encode(WorkspaceInfo(name: "rm"))
        let text = String(data: data, encoding: .utf8) ?? ""
        #expect(!text.contains("RoundBudget"))
    }

    /// Every config written before crow#1885 lacks the keys; a hand edit
    /// with a wrong type or an out-of-range value reads as unset instead of
    /// failing the whole config.
    @Test func missingWrongTypedOrOutOfRangeBudgetsDecodeAsUnset() throws {
        func decode(_ fields: String) throws -> WorkspaceInfo {
            let json = """
            {"workspaces": [{"id": "\(workspaceID)", "name": "rm", "provider": "github", "cli": "gh"\(fields)}]}
            """.data(using: .utf8)!
            return try JSONDecoder().decode(AppConfig.self, from: json).workspaces[0]
        }
        #expect(try decode("").reviewRoundLimits == .default)
        let wrong = try decode(#", "reviewRoundBudget": "two", "reviewHighRiskRoundBudget": true"#)
        #expect(wrong.reviewRoundBudget == nil)
        #expect(wrong.reviewHighRiskRoundBudget == nil)
        let outOfRange = try decode(#", "reviewRoundBudget": 0, "reviewHighRiskRoundBudget": 21"#)
        #expect(outOfRange.reviewRoundBudget == nil)
        #expect(outOfRange.reviewHighRiskRoundBudget == nil)
        let valid = try decode(#", "reviewRoundBudget": 1, "reviewHighRiskRoundBudget": 20"#)
        #expect(valid.reviewRoundLimits == ReviewRoundBudget.Limits(standard: 1, highRisk: 20))
    }
}
