import CrowCore
import Foundation

// MARK: - Second PRs (crow#1833)

extension PRLinkReconciler {
    /// Work out the open second-PR offers from this poll's viewer PRs and
    /// keep them in `appState.prOffers` (crow#1833). See ``SecondPROffers``.
    ///
    /// Runs on the same poll as ``applySessionPRLinks(viewerPRs:)``, after it,
    /// so a PR that pass just linked as a session's `pr` is held and never
    /// offered. No `gh` call: the viewer PRs are already fetched, and a
    /// worktree's git remote is read only when its branch heads an open PR
    /// (once per repo per pass).
    ///
    /// With the `threads.children` trial off, there are no offers (any left
    /// over are dropped) and nothing else changes.
    ///
    /// - Returns: the offers to spawn a child for without asking: every open
    ///   offer auto-adopt hasn't tried yet, while
    ///   `threads.children.autoAdopt` is on; else none.
    func applySecondPROffers(viewerPRs: [ViewerPR], config: AppConfig) -> [SessionPROffer] {
        guard ExperimentFlags.isOn(.threadsChildren, in: config) else {
            if !appState.prOffers.isEmpty { appState.prOffers = [:] }
            return []
        }
        let previous = appState.prOffers
        var slugs: [String: String] = [:]
        let current = SecondPROffers.detect(
            sessions: appState.sessions, links: appState.links, worktrees: appState.worktrees,
            openPRs: viewerPRs.map(SecondPROffers.OpenPR.init), previous: previous, now: Date()
        ) { worktree in
            if let slug = slugs[worktree.repoPath] { return slug }
            let slug = resolveRepoInfo(worktree: worktree).slug
            slugs[worktree.repoPath] = slug
            return slug
        }
        if current != previous { appState.prOffers = current }
        for offer in SecondPROffers.added(current, since: previous) {
            CrowLog.automation(
                "pr-offer: session=\(offer.sessionID.uuidString) offered \(offer.url) "
                + "(\(offer.reasons.map { $0.rawValue }.joined(separator: ",")))")
        }
        guard config.threads.children.autoAdopt else { return [] }
        return current.keys.sorted { $0.uuidString < $1.uuidString }.flatMap { current[$0] ?? [] }.filter { offer in
            guard let key = SecondPROffers.key(offer.url) else { return false }
            return autoAdoptTried.insert("\(offer.sessionID.uuidString)#\(key)").inserted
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

    /// Whether `offer`'s PR is still offered to its session: not dismissed,
    /// and not withdrawn because a child took it. Auto-adopt asks before
    /// each spawn, since the operator can answer while an earlier one runs.
    @MainActor
    public static func isStillOffered(_ offer: SessionPROffer, appState: AppState) -> Bool {
        guard let key = key(offer.url),
              appState.prOffers[offer.sessionID]?.contains(where: { Self.key($0.url) == key }) == true else {
            return false
        }
        let session = appState.sessions.first { $0.id == offer.sessionID }
        return session?.prOfferDismissals.contains(key) != true
    }

    /// What a parent's agent is told when a child it didn't spawn itself took
    /// over one of its worktrees (crow#1833): the Inbox's **Spawn a child**
    /// and auto-adopt run `spawn-child` for it, so the answer's `warning`
    /// never reaches it. One line, as Crow's other notices are.
    public static func takeoverNotice(childName: String, prURL: String, worktreePath: String, branch: String) -> String {
        let pr = prURL.isEmpty ? "a PR" : "PR \(prURL)"
        let branchText = branch.isEmpty ? "its branch" : "its branch `\(branch)`"
        return "Crow gave \(pr) to a child session, \(childName), which now owns the worktree \(worktreePath) "
            + "and \(branchText). Stop working there: don't edit, commit or push in that worktree. "
            + "Keep to this session's own PR.\n"
    }
}
