import Foundation
import CrowCore

// MARK: - SessionService facades (CROW-1113)
//
// Moved to its own file by CROW-1302. Spellings stay on `SessionService`
// so tests and other modules call them unchanged.

extension SessionService {
    @discardableResult
    public func createReviewSession(
        prURL: String, selectAfterCreate: Bool = false, runtime: AgentRuntime? = nil,
        origin: ReviewKickoffOrigin = .operator, parentSessionID: UUID? = nil
    ) async -> UUID? {
        await review.createReviewSession(
            prURL: prURL, selectAfterCreate: selectAfterCreate, runtime: runtime, origin: origin,
            parentSessionID: parentSessionID)
    }

    /// `createReviewSession` with the reason a kickoff started nothing
    /// (crow#1863), for `start-review`'s RPC error.
    public func startReviewSession(
        prURL: String, selectAfterCreate: Bool = false, runtime: AgentRuntime? = nil,
        origin: ReviewKickoffOrigin = .operator, parentSessionID: UUID? = nil
    ) async -> Result<UUID, ReviewKickoffFailure> {
        await review.startReviewSession(
            prURL: prURL, selectAfterCreate: selectAfterCreate, runtime: runtime, origin: origin,
            parentSessionID: parentSessionID)
    }

    /// Whether an automatic review kickoff of `prURL` can be dropped without
    /// a fetch: its review round budget is spent, and Crow has said so on the
    /// PR or is waiting to try a failed notice again (crow#1816). `labels`
    /// are the PR's label names as the caller already holds them, and
    /// `limits` the budgets of the workspace that claims its repo
    /// (``AppConfig/reviewRoundLimits(forRepoSlug:)``, crow#1885), nil when the
    /// budget is off.
    public func automaticReviewHeld(
        prURL: String, labels: [String], limits: ReviewRoundBudget.Limits? = .default
    ) -> Bool {
        review.automaticReviewHeld(prURL: prURL, labels: labels, limits: limits)
    }

    /// Filename of the launcher's initial prompt file for a session kind
    /// (see `ReviewSessionController.initialPromptFileName`).
    nonisolated static func initialPromptFileName(for kind: SessionKind) -> String? {
        ReviewSessionController.initialPromptFileName(for: kind)
    }

    /// Build the initial prompt for a review session
    /// (see `ReviewSessionController.buildReviewPrompt`).
    nonisolated static func buildReviewPrompt(
        prURL: String, prTitle: String, repoSlug: String, prNumber: Int,
        agentKind: AgentKind, skillBody: String? = nil, reviewInstructions: String? = nil,
        inlineSkill: Bool = false, roundArguments: String? = nil
    ) -> String {
        ReviewSessionController.buildReviewPrompt(
            prURL: prURL, prTitle: prTitle, repoSlug: repoSlug, prNumber: prNumber,
            agentKind: agentKind, skillBody: skillBody, reviewInstructions: reviewInstructions,
            inlineSkill: inlineSkill, roundArguments: roundArguments)
    }

    /// Inlined-SKILL substitutions for slash-command-less review agents
    /// (see `ReviewSessionController.cursorReviewPrompt`).
    nonisolated static func cursorReviewPrompt(
        skillBody: String, prURL: String, agentKind: AgentKind = .cursor, reviewInstructions: String? = nil,
        roundArguments: String? = nil
    ) -> String {
        ReviewSessionController.cursorReviewPrompt(
            skillBody: skillBody, prURL: prURL, agentKind: agentKind, reviewInstructions: reviewInstructions,
            roundArguments: roundArguments)
    }

    nonisolated static func shouldRefuseReviewHandoff(
        targetKind: AgentKind, sessionKind: SessionKind) -> Bool {
        ReviewSessionController.shouldRefuseReviewHandoff(
            targetKind: targetKind, sessionKind: sessionKind)
    }

    nonisolated static func shouldStripCursorReviewClone(
        agentKind: AgentKind, sessionKind: SessionKind) -> Bool {
        ReviewSessionController.shouldStripCursorReviewClone(
            agentKind: agentKind, sessionKind: sessionKind)
    }

    nonisolated static func shouldStripAntigravityReviewClone(
        agentKind: AgentKind, sessionKind: SessionKind) -> Bool {
        ReviewSessionController.shouldStripAntigravityReviewClone(
            agentKind: agentKind, sessionKind: sessionKind)
    }

    nonisolated static func shouldStripCodexReviewClone(
        agentKind: AgentKind, sessionKind: SessionKind) -> Bool {
        ReviewSessionController.shouldStripCodexReviewClone(
            agentKind: agentKind, sessionKind: sessionKind)
    }

    nonisolated static func stripCodexConfigFromReviewClone(clonePath: String) {
        ReviewSessionController.stripCodexConfigFromReviewClone(clonePath: clonePath)
    }

    nonisolated static func shouldStripMuseReviewClone(
        agentKind: AgentKind, sessionKind: SessionKind) -> Bool {
        ReviewSessionController.shouldStripMuseReviewClone(
            agentKind: agentKind, sessionKind: sessionKind)
    }

    nonisolated static func shouldStripGrokReviewClone(
        agentKind: AgentKind, sessionKind: SessionKind) -> Bool {
        ReviewSessionController.shouldStripGrokReviewClone(
            agentKind: agentKind, sessionKind: sessionKind)
    }

    nonisolated static func stripMuseConfigFromReviewClone(clonePath: String) {
        ReviewSessionController.stripMuseConfigFromReviewClone(clonePath: clonePath)
    }

    nonisolated static func stripAntigravityConfigFromReviewClone(clonePath: String) {
        ReviewSessionController.stripAntigravityConfigFromReviewClone(clonePath: clonePath)
    }

    nonisolated static func stripCursorConfigFromReviewClone(clonePath: String) {
        ReviewSessionController.stripCursorConfigFromReviewClone(clonePath: clonePath)
    }

    nonisolated static func stripGrokConfigFromReviewClone(clonePath: String) {
        ReviewSessionController.stripGrokConfigFromReviewClone(clonePath: clonePath)
    }

    nonisolated static func stripPriorCompatHooksForGrokHandoff(worktreePath: String) {
        ReviewSessionController.stripPriorCompatHooksForGrokHandoff(worktreePath: worktreePath)
    }
}
