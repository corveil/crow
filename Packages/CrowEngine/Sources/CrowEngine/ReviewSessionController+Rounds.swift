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
    /// label names, who asked, and the budgets of the workspace that claims
    /// its repo (crow#1885; nil, so every round starts, when its budget is off
    /// or none does, crow#1894).
    func reviewRoundGate(
        prURL: String, labels: [String], origin: ReviewKickoffOrigin, limits: ReviewRoundBudget.Limits? = .default
    ) -> ReviewRoundBudget.Gate {
        ReviewRoundBudget.gate(
            started: reviewRoundLedger(forPRURL: prURL)?.started ?? 0, labels: labels, origin: origin,
            limits: limits)
    }

    /// Whether an automatic kickoff of `prURL` can be dropped before anything
    /// is fetched: its budget is spent, and Crow has said so or is waiting to
    /// try a failed notice again
    /// (``ReviewRoundBudget/isHeld(ledger:labels:noticeRetryAfter:now:)``).
    /// The auto-review and self-review watchers ask it each poll, with the
    /// labels they already hold and the limits of the PR's workspace
    /// (crow#1885), so a PR at its limit costs no `gh` call. Never held with
    /// nil `limits`: the budget is off (crow#1894).
    func automaticReviewHeld(
        prURL: String, labels: [String], limits: ReviewRoundBudget.Limits? = .default, now: Date = Date()
    ) -> Bool {
        guard let budget = ReviewRoundBudget.budget(labels: labels, limits: limits) else { return false }
        let key = Self.spentNoticeKey(prURL: prURL, budget: budget)
        return ReviewRoundBudget.isHeld(
            ledger: reviewRoundLedger(forPRURL: prURL), labels: labels, limits: limits,
            noticeRetryAfter: spentNoticeRetryAfter[key], now: now)
    }

    /// The key of ``spentNoticeRetryAfter``: one PR at one budget, so a new
    /// budget (`crow:high-risk` added) isn't held by the old one's retry.
    static func spentNoticeKey(prURL: String, budget: Int) -> String { "\(prURL)#\(budget)" }

    /// Record that round `round` started on `prURL`, with its diff
    /// `baseline`: kept only when the PR has none yet, unless
    /// `replacingBaseline` (a round the operator started,
    /// ``ReviewRoundArguments/replacesBaseline``). Call it once the review
    /// session and its `.pr` link exist, so a kickoff that fails before then
    /// doesn't use up a round.
    ///
    /// Rounds count whether or not the budget is on, so turning it on applies
    /// to the ones a PR has had. A round started with the budget off
    /// (`budgeted` false) also forgets an earlier "budget spent" notice: the
    /// loop moved on, so if the budget comes back on and stops it, Crow says
    /// so again instead of stopping in silence (crow#1894).
    func recordReviewRoundStarted(
        prURL: String, round: Int, baseline: ReviewDiffBaseline? = nil, replacingBaseline: Bool = false,
        budgeted: Bool = true, now: Date = Date()
    ) {
        updateReviewRounds(forPRURL: prURL, now: now) { ledger in
            ledger.started = max(ledger.started, round)
            if ledger.baseline == nil || (replacingBaseline && baseline != nil) { ledger.baseline = baseline }
            if !budgeted { ledger.spentNoticeBudget = nil }
        }
    }

    /// What round `round` of `budget` (nil when the budget is off) on `prURL`
    /// is told about itself: the
    /// diff size now (`diffLines`, from the PR fetch the kickoff makes
    /// anyway), the baseline the growth stop measures from, and whether it
    /// fired. crowd decides all of it from its own ledger and who asked
    /// (`origin`), never from text in the PR.
    func reviewRoundArguments(
        prURL: String, round: Int, budget: Int?, diffLines: Int?, origin: ReviewKickoffOrigin
    ) -> ReviewRoundArguments {
        ReviewRoundArguments(
            round: round, budget: budget, diffLines: diffLines, ledger: reviewRoundLedger(forPRURL: prURL),
            origin: origin)
    }

    /// Rewrite the ledger on every `.pr` link to `prURL` and in the store's
    /// per-PR map, in memory and in the shared store (#728), so every copy
    /// agrees and the count survives a `crowd` restart and the retention
    /// reaper. Stamps the ledger with `now`, and drops from the map every PR
    /// Crow hasn't written for ``ReviewRoundLedger/retention``. The PR's
    /// history (``PRRoundHistory``, crow#1911) takes the change too, and the
    /// count of any PR from before it existed, so the prune loses none.
    private func updateReviewRounds(
        forPRURL url: String, now: Date = Date(), _ change: (inout ReviewRoundLedger) -> Void
    ) {
        var ledger = reviewRoundLedger(forPRURL: url) ?? ReviewRoundLedger(started: 0)
        let startedBefore = ledger.started
        change(&ledger)
        ledger.updatedAt = now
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
            var history = data.prRoundHistory ?? [:]
            for (pr, old) in byPR where history[pr]?.reviewRounds == nil {
                history[pr, default: PRRoundHistory()].reviewRounds = old.started
            }
            history[url, default: PRRoundHistory()].noteReviewRounds(before: startedBefore, after: ledger.started)
            data.prRoundHistory = history
            byPR[url] = ledger
            data.reviewRounds = ReviewRoundLedger.pruned(byPR, now: now)
        }
    }

    /// Decide whether a kickoff may start a round on `prURL`, and act on it.
    ///
    /// Past the budget for a kickoff the budget binds, it says so on the PR
    /// (``announceReviewBudgetSpent(prURL:repoSlug:started:budget:highRiskBudget:backend:now:)``)
    /// and returns nil without calling `retireStaleRound`: a refused kickoff
    /// must not end the round that is there. Otherwise it retires the stale
    /// round, then returns the round to start and its budget, nil when off.
    ///
    /// `limits` are the budgets of the workspace that claims `repoSlug`
    /// (crow#1885), resolved by the caller from the config it sampled. Nil
    /// means the budget is off (crow#1894): every round starts.
    ///
    /// `createReviewSession` calls it after its duplicate-round guard, so
    /// reusing a live round never reaches here and counts nothing.
    func openReviewRound(
        prURL: String, repoSlug: String, labels: [String], origin: ReviewKickoffOrigin,
        limits: ReviewRoundBudget.Limits? = .default,
        backend: CodeBackend?, now: Date = Date(), retireStaleRound: () -> Void
    ) async -> (round: Int, budget: Int?)? {
        switch reviewRoundGate(prURL: prURL, labels: labels, origin: origin, limits: limits) {
        case .spent(let started, let budget):
            Self.logKickoff(
                "budgetSpent", "\(prURL) \(started) of \(budget) rounds started; \(origin.rawValue) round not started")
            await announceReviewBudgetSpent(
                prURL: prURL, repoSlug: repoSlug, started: started, budget: budget,
                highRiskBudget: limits?.highRisk ?? budget, backend: backend, now: now)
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
    /// Once per budget, and only once it has said so: the ledger records the
    /// budget when the comment posts. While the calls run, and for
    /// ``ReviewRoundBudget/noticeRetryInterval`` after they fail,
    /// ``spentNoticeRetryAfter`` holds the PR, so a failing call isn't
    /// repeated on every poll. A label Crow can't add (no triage rights on
    /// someone else's repo) doesn't stop the comment, which says so. With no
    /// code backend nothing could ever post, so the notice is recorded as
    /// given. Either way the round doesn't start. `highRiskBudget` is the
    /// workspace's high-risk budget, which the comment names (crow#1885).
    func announceReviewBudgetSpent(
        prURL: String, repoSlug: String, started: Int, budget: Int,
        highRiskBudget: Int = ReviewRoundBudget.highRiskBudget, backend: CodeBackend?, now: Date = Date()
    ) async {
        if reviewRoundLedger(forPRURL: prURL)?.spentNoticeBudget == budget {
            CrowLog.automation("[ReviewBudget] \(prURL) budget \(budget) spent (\(started) rounds); already said so")
            return
        }
        let key = Self.spentNoticeKey(prURL: prURL, budget: budget)
        if let retryAfter = spentNoticeRetryAfter[key], now < retryAfter {
            CrowLog.automation("[ReviewBudget] \(prURL) budget \(budget) spent; notice retries after \(retryAfter)")
            return
        }
        CrowLog.automation("[ReviewBudget] \(prURL) budget \(budget) spent (\(started) rounds); no automatic round")
        guard let backend else {
            CrowLog.automation("[ReviewBudget] \(prURL) no code backend; label and comment skipped")
            recordSpentNotice(prURL: prURL, budget: budget, now: now)
            return
        }
        spentNoticeRetryAfter[key] = now.addingTimeInterval(ReviewRoundBudget.noticeRetryInterval)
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
        var labeled = true
        do {
            try await backend.addLabel(prURL: prURL, name: ReviewRoundBudget.needsHumanLabel)
        } catch {
            labeled = false
            CrowLog.automation("[ReviewBudget] \(prURL) add label failed: \(error.localizedDescription)")
        }
        do {
            try await backend.commentOnPR(
                prURL: prURL,
                body: ReviewRoundBudget.spentComment(
                    prURL: prURL, started: started, budget: budget, labeled: labeled,
                    highRiskBudget: highRiskBudget))
        } catch {
            CrowLog.automation(
                "[ReviewBudget] \(prURL) comment failed, trying again in "
                    + "\(Int(ReviewRoundBudget.noticeRetryInterval / 60)) minutes: \(error.localizedDescription)")
            return
        }
        spentNoticeRetryAfter[key] = nil
        recordSpentNotice(prURL: prURL, budget: budget, now: now)
    }

    /// Record that Crow said on `prURL` that `budget` is spent.
    private func recordSpentNotice(prURL: String, budget: Int, now: Date) {
        updateReviewRounds(forPRURL: prURL, now: now) { ledger in
            ledger.spentNoticeBudget = budget
        }
    }
}
