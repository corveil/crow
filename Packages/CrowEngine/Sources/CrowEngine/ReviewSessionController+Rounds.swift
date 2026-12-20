import Foundation
import CrowCore
import CrowProvider

// MARK: - Cross-model review and the review round budget (crow#1816)
//
// The mechanics half of crow#1816. The rules are pure, in CrowCore
// (`CrossModelReview`, `ReviewRoundBudget`); this file applies them to Crow's
// sessions and links. `createReviewSession` asks it which agent reviews a PR,
// whether another round may start, and records the round it starts.
extension ReviewSessionController {
    // MARK: Which agent reviews

    /// The PR's owning local work session: a work session with a `.pr` link
    /// to `prURL`. A live one wins over a completed or archived one. Nil when
    /// no local work session opened the PR (somebody else's PR, or one opened
    /// outside Crow).
    func owningWorkSession(forPRURL url: String) -> Session? {
        let owners = appState.sessions.filter { session in
            session.kind == .work
                && appState.links(for: session.id).contains { $0.linkType == .pr && $0.url == url }
        }
        return owners.first { $0.status != .completed && $0.status != .archived } ?? owners.first
    }

    /// The agent to review `prURL`.
    ///
    /// The configured review agent (`agentsByKind.review`, else the default),
    /// unless the owning work session's workspace turns on
    /// ``WorkspaceInfo/crossModelReview``: then the other model family from
    /// the agent that session runs (``CrossModelReview``). The workspace is
    /// the one that claims the owning session, found the way its gateway is:
    /// worktree path first, then the PR's repo slug. No owner, a config that
    /// can't be read, or an owner on an agent with no counterpart all get the
    /// configured agent, as before.
    ///
    /// So does a counterpart `canLaunch` says can't start on this machine
    /// (Codex not installed, say): a review that can't launch would still use
    /// up a round of the budget.
    func reviewAgentKind(
        forPRURL url: String, config: AppConfig?, devRoot: String,
        canLaunch: @MainActor (AgentKind) -> Bool = ReviewSessionController.agentCanLaunch
    ) -> AgentKind {
        let configured = appState.agentKind(for: .review)
        guard let config, let owner = owningWorkSession(forPRURL: url) else { return configured }
        let match = SessionService.gatewayMatch(
            worktreePath: appState.primaryWorktree(for: owner.id)?.worktreePath,
            prLinks: appState.links(for: owner.id),
            devRoot: devRoot,
            config: config)
        let workspace = match?.workspaceID.flatMap { id in config.workspaces.first { $0.id == id } }
        let chosen = CrossModelReview.reviewAgent(
            configured: configured, author: owner.agentKind, enabled: workspace?.crossModelReview == true)
        guard chosen != configured, !canLaunch(chosen) else { return chosen }
        CrowLog.automation(
            "[ReviewAgent] \(url) cross-model review picked \(chosen.rawValue), which can't launch here; using \(configured.rawValue)")
        return configured
    }

    /// Whether `kind` can launch here: registered, with a binary that passes
    /// the same identity check its launch makes (`launchBinary()`, as the
    /// agent handoff gate asks).
    static func agentCanLaunch(_ kind: AgentKind) -> Bool {
        AgentRegistry.shared.agent(for: kind)?.launchBinary() != nil
    }

    // MARK: The round budget

    /// The `.pr` links to `prURL`, on every session: the owning work session
    /// and each review session, completed ones included.
    private func prLinks(forPRURL url: String) -> [SessionLink] {
        appState.links.values.joined().filter { $0.linkType == .pr && $0.url == url }
    }

    /// The review rounds Crow has started on `prURL`: every copy merged, the
    /// one on each of its `.pr` links and the store's per-PR copy that
    /// outlives the sessions (``ReviewRoundLedger/merging(_:)``). Nil when
    /// Crow has started none it still has a record of.
    func reviewRoundLedger(forPRURL url: String) -> ReviewRoundLedger? {
        let copies = prLinks(forPRURL: url).compactMap(\.reviewRounds)
            + [store.data.reviewRounds?[url]].compactMap { $0 }
        return copies.reduce(nil) { merged, copy in merged?.merging(copy) ?? copy }
    }

    /// Whether a kickoff may start another round on `prURL`, given the PR's
    /// label names and who asked.
    func reviewRoundGate(prURL: String, labels: [String], origin: ReviewKickoffOrigin) -> ReviewRoundBudget.Gate {
        ReviewRoundBudget.gate(
            started: reviewRoundLedger(forPRURL: prURL)?.started ?? 0, labels: labels, origin: origin)
    }

    /// Whether an automatic kickoff of `prURL` can be dropped before anything
    /// is fetched: its budget is spent and Crow has said so
    /// (``ReviewRoundBudget/isHeld(ledger:labels:)``). The auto-review and
    /// self-review watchers ask it each poll, with the labels they already
    /// hold, so a PR at its limit costs no `gh` call.
    func automaticReviewHeld(prURL: String, labels: [String]) -> Bool {
        ReviewRoundBudget.isHeld(ledger: reviewRoundLedger(forPRURL: prURL), labels: labels)
    }

    /// Record that round `round` started on `prURL`, and its diff `baseline`
    /// when the PR has none yet. Call it once the review session and its
    /// `.pr` link exist, so a kickoff that fails before then doesn't use up a
    /// round.
    func recordReviewRoundStarted(prURL: String, round: Int, baseline: ReviewDiffBaseline? = nil) {
        updateReviewRounds(forPRURL: prURL) { ledger in
            ledger.started = max(ledger.started, round)
            if ledger.baseline == nil { ledger.baseline = baseline }
        }
    }

    /// What round `round` of `budget` on `prURL` is told about itself: the
    /// diff size now (`diffLines`, from the PR fetch the kickoff makes
    /// anyway), the baseline the growth stop measures from, and whether it
    /// fired. crowd decides all of it from its own ledger, never from text
    /// in the PR.
    func reviewRoundArguments(prURL: String, round: Int, budget: Int, diffLines: Int?) -> ReviewRoundArguments {
        ReviewRoundArguments(
            round: round, budget: budget, diffLines: diffLines, ledger: reviewRoundLedger(forPRURL: prURL))
    }

    /// Rewrite the ledger on every `.pr` link to `prURL` and in the store's
    /// per-PR map, in memory and in the shared store (#728), so every copy
    /// agrees and the count survives a `crowd` restart and the retention
    /// reaper.
    private func updateReviewRounds(forPRURL url: String, _ change: (inout ReviewRoundLedger) -> Void) {
        var ledger = reviewRoundLedger(forPRURL: url) ?? ReviewRoundLedger(started: 0)
        change(&ledger)
        var changedIDs: Set<UUID> = []
        for (sessionID, links) in appState.links {
            var updated = links
            for index in updated.indices where updated[index].linkType == .pr && updated[index].url == url {
                updated[index].reviewRounds = ledger
                changedIDs.insert(updated[index].id)
            }
            if updated.contains(where: { changedIDs.contains($0.id) }) {
                appState.links[sessionID] = updated
            }
        }
        store.mutate { data in
            for index in data.links.indices where changedIDs.contains(data.links[index].id) {
                data.links[index].reviewRounds = ledger
            }
            var byPR = data.reviewRounds ?? [:]
            byPR[url] = ledger
            data.reviewRounds = byPR
        }
    }

    /// Decide whether a kickoff may start a round on `prURL`, and act on it.
    ///
    /// Past the budget for an automatic kickoff, it says so on the PR
    /// (``announceReviewBudgetSpent(prURL:repoSlug:started:budget:backend:)``)
    /// and returns nil without calling `retireStaleRound`: a refused kickoff
    /// must not end the round that is there. Otherwise it retires the stale
    /// round, then returns the round to start and its budget.
    ///
    /// `createReviewSession` calls it after its duplicate-round guard, so
    /// reusing a live round never reaches here and counts nothing.
    func openReviewRound(
        prURL: String, repoSlug: String, labels: [String], origin: ReviewKickoffOrigin,
        backend: CodeBackend?, retireStaleRound: () -> Void
    ) async -> (round: Int, budget: Int)? {
        switch reviewRoundGate(prURL: prURL, labels: labels, origin: origin) {
        case .spent(let started, let budget):
            Self.logKickoff(
                "budgetSpent", "\(prURL) \(started) of \(budget) rounds started; \(origin.rawValue) round not started")
            await announceReviewBudgetSpent(
                prURL: prURL, repoSlug: repoSlug, started: started, budget: budget, backend: backend)
            return nil
        case .start(let round, let budget):
            retireStaleRound()
            return (round, budget)
        }
    }

    /// Say on the PR that its review budget is spent: add
    /// `crow:needs-human` and post Crow's "budget spent" comment, which says
    /// it is not an approval. Crow never sets `crow/review` here, so a
    /// self-review's merge gate stays shut.
    ///
    /// Once per budget: the ledger records the budget before the calls go out,
    /// so a slow or failing call is never repeated on every poll. A failed call
    /// is logged; the round still doesn't start.
    func announceReviewBudgetSpent(
        prURL: String, repoSlug: String, started: Int, budget: Int, backend: CodeBackend?
    ) async {
        if reviewRoundLedger(forPRURL: prURL)?.spentNoticeBudget == budget {
            CrowLog.automation("[ReviewBudget] \(prURL) budget \(budget) spent (\(started) rounds); already said so")
            return
        }
        updateReviewRounds(forPRURL: prURL) { ledger in
            ledger.started = max(ledger.started, started)
            ledger.spentNoticeBudget = budget
        }
        CrowLog.automation("[ReviewBudget] \(prURL) budget \(budget) spent (\(started) rounds); no automatic round")
        guard let backend else {
            CrowLog.automation("[ReviewBudget] \(prURL) no code backend; label and comment skipped")
            return
        }
        do {
            try await backend.ensureLabel(
                repo: repoSlug, name: ReviewRoundBudget.needsHumanLabel,
                color: ReviewRoundBudget.needsHumanLabelColor,
                description: ReviewRoundBudget.needsHumanLabelDescription)
        } catch {
            // Go on to the add: a label that exists but couldn't be "created"
            // for another reason can still be added.
            CrowLog.automation("[ReviewBudget] \(prURL) ensure label failed: \(error.localizedDescription)")
        }
        do {
            try await backend.addLabel(prURL: prURL, name: ReviewRoundBudget.needsHumanLabel)
        } catch {
            CrowLog.automation("[ReviewBudget] \(prURL) add label failed: \(error.localizedDescription)")
        }
        do {
            try await backend.commentOnPR(
                prURL: prURL, body: ReviewRoundBudget.spentComment(prURL: prURL, started: started, budget: budget))
        } catch {
            CrowLog.automation("[ReviewBudget] \(prURL) comment failed: \(error.localizedDescription)")
        }
    }
}
