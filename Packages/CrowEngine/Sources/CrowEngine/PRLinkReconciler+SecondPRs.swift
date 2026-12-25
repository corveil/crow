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
    /// either: ``readOrigins(viewerPRs:secondPRs:)`` has read the remotes of
    /// the worktrees whose branch heads an open PR.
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
        for offer in SecondPROffers.added(current, since: previous) {
            CrowLog.automation(
                "pr-offer: session=\(offer.sessionID.uuidString) offered \(offer.url) "
                + "(\(offer.reasons.map { $0.rawValue }.joined(separator: ",")))")
        }
        guard config.threads.children.autoAdopt else { return [] }
        // A session's first PR is never adopted unattended: until it holds a
        // PR of its own, a PR it opened may be that one, waiting on its
        // `add-link --type pr`. Not marked tried, so it is handed over once
        // the session has its PR.
        return current.keys.sorted { $0.uuidString < $1.uuidString }.flatMap { current[$0] ?? [] }.filter { offer in
            guard let key = SecondPROffers.key(offer.url),
                  SecondPROffers.sessionHoldsAnotherPR(offer, appState: appState) else { return false }
            return autoAdoptTried.insert(Self.autoAdoptKey(sessionID: offer.sessionID, prKey: key)).inserted
        }
    }

    static func autoAdoptKey(sessionID: UUID, prKey: String) -> String { "\(sessionID.uuidString)#\(prKey)" }

    /// Hand `offer` to auto-adopt again on a later poll: the adopter didn't
    /// spawn for it (a setting turned off since this poll, its session's own
    /// PR gone, its branch checked out in the parent's primary worktree), so
    /// it hasn't used its one try.
    func retryAutoAdopt(_ offer: SessionPROffer) {
        guard let key = SecondPROffers.key(offer.url) else { return }
        autoAdoptTried.remove(Self.autoAdoptKey(sessionID: offer.sessionID, prKey: key))
    }
}

// MARK: - Offer bookkeeping shared by the RPCs

extension SecondPROffers {
    /// Drop every open offer unless the `threads.children` trial is on in
    /// `config`. The PR-link pass does the same on its next poll; `flag-set`
    /// and `flag-verdict` call this so turning the trial off takes the
    /// Inbox's cards and the rows' `pr_offers` away at once.
    @MainActor
    public static func dropUnlessTrialOn(_ config: AppConfig, appState: AppState) {
        guard !ExperimentFlags.isOn(.threadsChildren, in: config), !appState.prOffers.isEmpty else { return }
        appState.prOffers = [:]
    }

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

    /// Whether `offer`'s session holds a PR of its own, another than the one
    /// offered, as a live primary `pr` link. Auto-adopt takes only such
    /// offers (crow#1833): before that, a PR the session opened may be its
    /// first, which its agent is about to link.
    @MainActor
    public static func sessionHoldsAnotherPR(_ offer: SessionPROffer, appState: AppState) -> Bool {
        guard let key = key(offer.url),
              let session = appState.sessions.first(where: { $0.id == offer.sessionID }),
              ChildSpawn.isLive(session) else { return false }
        return (appState.links[offer.sessionID] ?? []).contains { link in
            guard link.linkType == .pr, !link.isSecondary, let own = Self.key(link.url) else { return false }
            return own != key
        }
    }

    /// Whether `offer`'s branch is checked out in `primary`, its session's
    /// primary worktree, in the PR's own repo (crow#1833). `spawn-child`
    /// refuses then, since a child can't take the worktree its parent's agent
    /// works in, so auto-adopt waits until the parent has switched back. Asks
    /// git for the worktree's branch and its `origin`: a session's worktrees
    /// in other repos often share one branch name.
    public static func isCheckedOutInPrimary(
        _ offer: SessionPROffer, primary: SessionWorktree, git: WorktreeSessionSettings.Git
    ) async -> Bool {
        guard !offer.branch.isEmpty,
              case .success(let head) = await git(["rev-parse", "--abbrev-ref", "HEAD"], primary.worktreePath),
              head.trimmingCharacters(in: .whitespacesAndNewlines) == offer.branch,
              case .success(let remote) = await git(["remote", "get-url", "origin"], primary.worktreePath)
        else { return false }
        var url = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        if url.hasSuffix(".git") { url = String(url.dropLast(4)) }
        return PRLinkReconciler.extractSlug(fromRemote: url).lowercased() == offer.repo.lowercased()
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
