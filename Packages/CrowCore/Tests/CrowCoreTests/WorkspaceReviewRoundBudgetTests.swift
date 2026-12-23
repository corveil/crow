import Foundation
import Testing
@testable import CrowCore

/// The per-workspace review round budget (crow#1885): how a workspace's
/// `reviewRoundBudget` resolves into the budget the gate, the hold and the
/// "budget spent" comment use.
@Suite("Per-workspace review round budget")
struct WorkspaceReviewRoundBudgetTests {
    private let workspaceID = "00000000-0000-0000-0000-000000000001"

    // MARK: - Resolution

    @Test func anUnsetBudgetIsCrowsDefault() {
        #expect(ReviewRoundBudget.standardBudget == 3)
        #expect(WorkspaceInfo(name: "rm", reviewRoundBudgetEnabled: true).effectiveReviewRoundBudget == 3)
        #expect(WorkspaceInfo(name: "rm", reviewRoundBudgetEnabled: true, reviewRoundBudget: 6)
            .effectiveReviewRoundBudget == 6)
    }

    @Test func configResolvesTheBudgetByRepoSlug() {
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "tight", alwaysInclude: ["acme/app"], reviewRoundBudgetEnabled: true, reviewRoundBudget: 2),
            WorkspaceInfo(name: "default", autoReviewRepos: ["other/*"], reviewRoundBudgetEnabled: true),
        ])
        #expect(config.reviewRoundBudget(forRepoSlug: "acme/app") == 2)
        #expect(config.reviewRoundBudget(forRepoSlug: "other/lib") == 3)
        // A repo no workspace claims has no budget (crow#1894).
        #expect(config.reviewRoundBudget(forRepoSlug: "nobody/claims") == nil)
    }

    // MARK: - Off by default (crow#1894)

    /// Off is no budget at all, also for a workspace that set its number.
    @Test func aWorkspaceThatDidNotTurnTheBudgetOnHasNone() {
        #expect(WorkspaceInfo(name: "rm").effectiveReviewRoundBudget == nil)
        #expect(WorkspaceInfo(name: "rm", reviewRoundBudget: 2).effectiveReviewRoundBudget == nil)
    }

    /// Every origin starts, however many rounds have run.
    @Test(arguments: [ReviewKickoffOrigin.requested, .selfReview, .mcp, .operator])
    func withNoBudgetEveryRoundStarts(origin: ReviewKickoffOrigin) {
        #expect(ReviewRoundBudget.gate(started: 3, origin: origin, budget: nil) == .start(round: 4, budget: nil))
        #expect(ReviewRoundBudget.gate(started: 50, origin: origin, budget: nil) == .start(round: 51, budget: nil))
    }

    @Test func withNoBudgetNothingIsHeld() {
        let now = Date()
        #expect(!ReviewRoundBudget.isHeld(
            ledger: ReviewRoundLedger(started: 9, spentNoticeBudget: 3), budget: nil,
            noticeRetryAfter: now.addingTimeInterval(60), now: now))
    }

    @Test func withNoBudgetTheRoundIsPassedAlone() {
        let arguments = ReviewRoundArguments(
            round: 4, budget: nil, diffLines: 190, ledger: ReviewRoundLedger(
                started: 3, baseline: ReviewDiffBaseline(round: 1, lines: 120)), origin: .requested)
        // The growth stop works with the budget off.
        #expect(arguments.rendered == "--round 4 --diff 190 --baseline 120@1 --growth-stop")
    }

    // MARK: - Gate, hold and comment under a workspace's budget

    /// With `--review-round-budget 2`, a third automatic round is refused.
    @Test func aWorkspaceBudgetOfTwoRefusesTheThirdAutomaticRound() {
        #expect(ReviewRoundBudget.gate(started: 1, origin: .requested, budget: 2)
            == .start(round: 2, budget: 2))
        #expect(ReviewRoundBudget.gate(started: 2, origin: .requested, budget: 2)
            == .spent(started: 2, budget: 2))
        #expect(ReviewRoundBudget.gate(started: 2, origin: .selfReview, budget: 2)
            == .spent(started: 2, budget: 2))
        #expect(ReviewRoundBudget.gate(started: 2, origin: .mcp, budget: 2)
            == .spent(started: 2, budget: 2))
        // Operator rounds stay unbound.
        #expect(ReviewRoundBudget.gate(started: 2, origin: .operator, budget: 2)
            == .start(round: 3, budget: 2))
    }

    @Test func theHoldUsesTheWorkspaceBudget() {
        let ledger = ReviewRoundLedger(started: 2, spentNoticeBudget: 2)
        #expect(ReviewRoundBudget.isHeld(ledger: ledger, budget: 2))
        // Under the default the same ledger still has a round left.
        #expect(!ReviewRoundBudget.isHeld(ledger: ledger))
    }

    @Test func theSpentCommentNamesTheWorkspaceBudget() {
        let body = ReviewRoundBudget.spentComment(
            prURL: "https://github.com/acme/app/pull/9", started: 2, budget: 2)
        #expect(body.contains("Crow has started 2 review rounds on this pull request, and its budget is 2."))
    }

    // MARK: - Persistence

    @Test func budgetsRoundTripAndAreWritten() throws {
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "rm", reviewRoundBudgetEnabled: true, reviewRoundBudget: 2),
            WorkspaceInfo(name: "off", reviewRoundBudget: 7),
        ])
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.workspaces[0].reviewRoundBudgetEnabled)
        #expect(!decoded.workspaces[1].reviewRoundBudgetEnabled)
        #expect(decoded.workspaces[1].reviewRoundBudget == 7)
        #expect(decoded.workspaces[0].reviewRoundBudget == 2)
        let text = String(data: data, encoding: .utf8) ?? ""
        #expect(text.contains("\"reviewRoundBudget\""))
    }

    @Test func unsetBudgetsAreNotWritten() throws {
        let data = try JSONEncoder().encode(WorkspaceInfo(name: "rm"))
        let text = String(data: data, encoding: .utf8) ?? ""
        #expect(!text.contains("\"reviewRoundBudget\""))
    }

    /// Every config written before crow#1885 lacks the key; a hand edit with a
    /// wrong type or an out-of-range value reads as unset instead of failing
    /// the whole config.
    @Test func missingWrongTypedOrOutOfRangeBudgetsDecodeAsUnset() throws {
        #expect(try decode("").effectiveReviewRoundBudget == nil)
        // A config from before crow#1894 with a number set: off, number kept.
        let numberOnly = try decode(#", "reviewRoundBudget": 2"#)
        #expect(!numberOnly.reviewRoundBudgetEnabled)
        #expect(numberOnly.reviewRoundBudget == 2)
        #expect(try decode(#", "reviewRoundBudgetEnabled": "yes""#).reviewRoundBudgetEnabled == false)
        #expect(try decode(#", "reviewRoundBudget": "two""#).reviewRoundBudget == nil)
        #expect(try decode(#", "reviewRoundBudget": 0"#).reviewRoundBudget == nil)
        #expect(try decode(#", "reviewRoundBudget": 21"#).reviewRoundBudget == nil)
        #expect(try decode(#", "reviewRoundBudgetEnabled": true, "reviewRoundBudget": 1"#)
            .effectiveReviewRoundBudget == 1)
    }

    /// crow#1914 removed the high-risk budget. A config that still sets it, to
    /// any value, loads with the key ignored, and the next save drops it.
    @Test(arguments: ["5", "true", "\"five\"", "null"])
    func aRemovedHighRiskBudgetIsIgnored(value: String) throws {
        let workspace = try decode(
            #", "reviewRoundBudgetEnabled": true, "reviewRoundBudget": 2, "reviewHighRiskRoundBudget": \#(value)"#)
        #expect(workspace.name == "rm")
        #expect(workspace.effectiveReviewRoundBudget == 2)
        let saved = String(data: try JSONEncoder().encode(workspace), encoding: .utf8) ?? ""
        #expect(!saved.contains("HighRisk"))
    }

    private func decode(_ fields: String) throws -> WorkspaceInfo {
        let json = """
        {"workspaces": [{"id": "\(workspaceID)", "name": "rm", "provider": "github", "cli": "gh"\(fields)}]}
        """.data(using: .utf8)!
        return try JSONDecoder().decode(AppConfig.self, from: json).workspaces[0]
    }
}
