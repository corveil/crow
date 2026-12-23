import Foundation
import CrowCore
import CrowProvider

// MARK: - Cross-model review and review rounds (crow#1816)
//
// The mechanics half of crow#1816. The rules are pure, in CrowCore
// (`CrossModelReview`, `ReviewRoundArguments`, `ReviewGrowth`); this file
// applies them to Crow's sessions and links. `createReviewSession` asks it which
// agent reviews a PR and which round comes next, and records the round it starts.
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
    /// (Codex not installed, say): a review that can't launch would still count
    /// as a round.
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

    // MARK: The round count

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

    /// The number of the next round on `prURL`. There is no cap: a new head
    /// gets a round however many the PR has had (crow#1917).
    func nextReviewRound(forPRURL url: String) -> Int {
        (reviewRoundLedger(forPRURL: url)?.started ?? 0) + 1
    }

    /// Record that round `round` started on `prURL`, with its diff
    /// `baseline`: kept only when the PR has none yet, unless
    /// `replacingBaseline` (a round the operator started,
    /// ``ReviewRoundArguments/replacesBaseline``). Call it once the review
    /// session and its `.pr` link exist, so a kickoff that fails before then
    /// doesn't count as one.
    func recordReviewRoundStarted(
        prURL: String, round: Int, baseline: ReviewDiffBaseline? = nil, replacingBaseline: Bool = false,
        now: Date = Date()
    ) {
        updateReviewRounds(forPRURL: prURL, now: now) { ledger in
            ledger.started = max(ledger.started, round)
            if ledger.baseline == nil || (replacingBaseline && baseline != nil) { ledger.baseline = baseline }
        }
    }

    /// What round `round` on `prURL` is told about itself: the diff size now
    /// (`diffLines`, from the PR fetch the kickoff makes anyway), the
    /// baseline the growth stop measures from, and whether it fired. crowd
    /// decides all of it from its own ledger and who asked (`origin`), never
    /// from text in the PR.
    func reviewRoundArguments(
        prURL: String, round: Int, diffLines: Int?, origin: ReviewKickoffOrigin
    ) -> ReviewRoundArguments {
        ReviewRoundArguments(
            round: round, diffLines: diffLines, ledger: reviewRoundLedger(forPRURL: prURL), origin: origin)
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
}
