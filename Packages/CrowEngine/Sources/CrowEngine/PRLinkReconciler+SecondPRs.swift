import CrowCore
import Foundation

// MARK: - Second PRs (crow#1833)

extension PRLinkReconciler {
    /// Work out the open second-PR offers from this poll's viewer PRs and
    /// keep them in `appState.prOffers` (crow#1833). See ``SecondPROffers``.
    ///
    /// Runs on the same poll as ``applySessionPRLinks(viewerPRs:)``, after it,
    /// so a PR that pass just linked as a session's `pr` is held and never
    /// offered. No `gh` call: the viewer PRs are already fetched. No git
    /// either: ``readOrigins(viewerPRs:)`` has read the remotes of the
    /// worktrees whose branch heads an open PR.
    ///
    /// Crow offers and never spawns a child on its own (crow#1986): a second
    /// PR may belong with the first, as a stacked one does, and only the
    /// operator or the session's agent can say.
    func applySecondPROffers(viewerPRs: [ViewerPR]) {
        let previous = appState.prOffers
        let current = SecondPROffers.detect(
            sessions: appState.sessions, links: appState.links, worktrees: appState.worktrees,
            openPRs: viewerPRs.map(SecondPROffers.OpenPR.init), previous: previous, now: Date()
        ) { worktree in
            guard isOriginUnread(worktree) else { return resolveRepoInfo(worktree: worktree).slug }
            // A slow git doesn't withdraw the offer this worktree already made.
            return previous[worktree.sessionID]?
                .first { $0.branch == worktree.branch && $0.reasons.contains(.worktree) }?.repo ?? ""
        }
        if current != previous { appState.prOffers = current }
        secondPRsRead = true
        for offer in SecondPROffers.added(current, since: previous) {
            CrowLog.automation(
                "pr-offer: session=\(offer.sessionID.uuidString) offered \(offer.url) "
                + "(\(offer.reasons.map { $0.rawValue }.joined(separator: ",")))")
        }
    }
}

// MARK: - Offer bookkeeping shared by the RPCs

extension SecondPROffers {
    /// Drop the open offers of the PR `key` (``key(_:)``), from `sessionID`
    /// only or from every session: the operator dismissed it, or a child now
    /// holds it. The next poll would drop them too; this makes the Inbox card
    /// go at once. Returns how many went.
    @MainActor
    @discardableResult
    public static func withdraw(key: String, sessionID: UUID? = nil, appState: AppState) -> Int {
        var removed = 0
        var offers = appState.prOffers
        for (id, list) in offers where sessionID == nil || id == sessionID {
            let kept = list.filter { Self.key($0.url) != key }
            removed += list.count - kept.count
            offers[id] = kept.isEmpty ? nil : kept
        }
        if removed > 0 { appState.prOffers = offers }
        return removed
    }

    /// What a parent's agent is told when a child it didn't spawn itself took
    /// over one of its worktrees (crow#1833): the Inbox's **Spawn a child**
    /// runs `spawn-child` for it, so the answer's `warning` never reaches it.
    /// One line, as Crow's other notices are.
    public static func takeoverNotice(childName: String, prURL: String, worktreePath: String, branch: String) -> String {
        let pr = prURL.isEmpty ? "a PR" : "PR \(prURL)"
        let branchText = branch.isEmpty ? "its branch" : "its branch `\(branch)`"
        return "Crow gave \(pr) to a child session, \(childName), which now owns the worktree \(worktreePath) "
            + "and \(branchText). Stop working there: don't edit, commit or push in that worktree. "
            + "Keep to this session's own PR.\n"
    }
}
