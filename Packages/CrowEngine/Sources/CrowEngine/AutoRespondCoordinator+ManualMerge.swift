import Foundation
import CrowCore
import CrowProvider

// MARK: - Manual direct merge (CROW-1598)

extension AutoRespondCoordinator {
    /// The provider whose code backend serves `session`: `codeProvider ??
    /// provider` (ADR 0005, #420), GitHub when unset or when that provider
    /// has no code surface (Jira). The one rule `resolveCodeBackend` and the
    /// web's `can_direct_merge` both use. A Manager's follows its PR link.
    public nonisolated static func codeProvider(for session: Session?, links: [SessionLink] = []) -> Provider {
        let provider = session.flatMap { managerCodeProvider(for: $0, links: links) }
            ?? session?.codeProvider ?? session?.provider ?? .github
        return provider == .jira ? .github : provider
    }

    /// The host of the PR a Manager links (crow#2089), nil for any other
    /// session or a host the URL doesn't tell. A Manager works across repos,
    /// so unlike a work session nothing set its code provider at creation.
    nonisolated static func managerCodeProvider(for session: Session, links: [SessionLink]) -> Provider? {
        guard session.isManager else { return nil }
        return links.first { $0.linkType == .pr }.flatMap { Validation.detectProviderFromURL($0.url) }
    }

    /// Whether **Merge PR** merges `session`'s PR through the daemon instead
    /// of prompting its agent: its code backend has `.directMerge` (GitHub
    /// today; GitLab keeps the prompt).
    public nonisolated static func supportsDirectMerge(session: Session?, links: [SessionLink] = []) -> Bool {
        ProviderManager.codeCapabilities(for: codeProvider(for: session, links: links)).contains(.directMerge)
    }

    /// Whether the session with `sessionID` merges directly.
    public func supportsDirectMerge(sessionID: UUID) -> Bool {
        Self.supportsDirectMerge(
            session: appState.sessions.first(where: { $0.id == sessionID }), links: appState.links(for: sessionID))
    }

    /// Merge the session's PR through its code backend, without the agent
    /// (CROW-1598). Re-reads the PR, applies ``ManualMergePolicy``, then
    /// merges pinned to the head it read (`expectedHeadSha`, the head the
    /// operator was shown, when given). A `BEHIND` PR gets its branch updated
    /// instead. After a merge, a running agent is told its branch is gone.
    ///
    /// Where the merge train acts it merges nothing: it puts the PR at the
    /// front of the train (crow#1983). `caller` is the session the request came
    /// from, nil for the operator.
    ///
    /// Needs no terminal and no running agent: that's the point. A refusal or
    /// failure changes nothing on the host, and the caller can offer the
    /// prompt path (``dispatchManual(action:sessionID:)``) instead.
    public func mergePRDirectly(
        sessionID: UUID, expectedHeadSha: String?, caller: UUID? = nil
    ) async -> ManualMergeResult {
        guard let prLink = appState.links(for: sessionID).first(where: { $0.linkType == .pr }) else {
            CrowLog.info("[QuickAction] Skipping direct merge for session \(sessionID.uuidString): no PR link")
            return .noPRLink
        }
        let backend = resolveCodeBackend(forSessionID: sessionID)
        guard backend.capabilities.contains(.directMerge) else {
            return .refused(gate: .unsupported, reason: "\(backend.provider) PRs can't be merged by Crow directly")
        }
        guard manualMergeInFlight.insert(sessionID).inserted else {
            return .refused(gate: .inProgress, reason: "a merge of this PR is already running")
        }
        defer { manualMergeInFlight.remove(sessionID) }

        let prURL = prLink.url
        let snapshot: PRMergeSnapshot
        do {
            snapshot = try await backend.fetchMergeSnapshot(prURL: prURL)
        } catch {
            CrowLog.info("[QuickAction] Direct merge of \(prURL) failed reading the PR: \(error.localizedDescription)")
            return .failed(reason: "couldn't read the PR from \(backend.provider): \(error.localizedDescription)")
        }

        if let onTrain = await mergeTrainHandoff(sessionID, prURL, snapshot, expectedHeadSha, caller) {
            CrowLog.info("[QuickAction] Merge PR of \(prURL) went to the merge train: \(onTrain)")
            return onTrain
        }

        // The review rule (crow#1817): the board's, plus the repo's
        // merge-without-review and self-review lists, as for the watcher.
        let repo = snapshot.repoNameWithOwner.isEmpty
            ? (SessionAutonomy.prRepoSlug(fromURL: prURL) ?? "") : snapshot.repoNameWithOwner
        switch ManualMergePolicy.decide(
            snapshot, expectedHeadSha: expectedHeadSha,
            canUpdateBranch: backend.capabilities.contains(.updateBranch),
            rules: manualMergeRulesProvider(sessionID, repo)) {
        case .refuse(let gate, let reason):
            CrowLog.info("[QuickAction] Direct merge of \(prURL) refused (\(gate.rawValue)): \(reason)")
            return .refused(gate: gate, reason: reason)

        case .updateBranch:
            do {
                try await backend.updateBranch(prURL: prURL)
            } catch {
                CrowLog.info("[QuickAction] Updating the branch of \(prURL) failed: \(error.localizedDescription)")
                return .failed(reason: "\(prURL) is behind its base branch and updating it failed: \(error.localizedDescription)")
            }
            CrowLog.info("[QuickAction] \(prURL) was behind its base; asked GitHub to update the branch")
            return .branchUpdating(prNumber: snapshot.number)

        case .merge(let method):
            do {
                try await backend.merge(prURL: prURL, method: method, matchHeadCommit: snapshot.headRefOid)
            } catch where ManualMergePolicy.isHeadMismatch(error) {
                let reason = "PR #\(snapshot.number) changed since you looked: a new commit landed before the merge. "
                    + "Look at the new commits, then merge again"
                CrowLog.info("[QuickAction] Direct merge of \(prURL) refused by the host: head moved")
                return .refused(gate: .headChanged, reason: reason)
            } catch {
                CrowLog.info("[QuickAction] Direct merge of \(prURL) failed: \(error.localizedDescription)")
                return .failed(reason: error.localizedDescription)
            }
            CrowLog.info("[QuickAction] Merged \(prURL) (\(method.rawValue), head \(snapshot.headRefOid)) without the agent")
            markPRMerged(sessionID: sessionID, prURL: prURL, headSha: snapshot.headRefOid)
            let notified = notifyAgentOfMerge(
                sessionID: sessionID, prNumber: snapshot.number, prURL: prURL, branch: snapshot.headRefName)
            return .merged(prNumber: snapshot.number, method: method, agentNotified: notified)
        }
    }

    /// Show the merge in the session's PR status now, not on the next board
    /// poll (CROW-1602). Until a poll catches up, every client renders from
    /// `appState.prStatus`, and a pre-merge status there means a live
    /// **Merge PR** on any page that didn't make the click: a reload, another
    /// tab, the desktop window, a phone.
    ///
    /// Also leaves a ``PendingMergedPR`` mark so a poll that started before
    /// the merge can't write the open PR back (the #838 pattern), and pushes
    /// `changed` the way a poll does so open clients re-render.
    func markPRMerged(sessionID: UUID, prURL: String, headSha: String, now: Date = Date()) {
        // No status yet (no poll has seen the PR): the merge gates required
        // an approval and passing checks, so start from those.
        var status = appState.prStatus[sessionID] ?? PRStatus(checksPass: .passing, reviewStatus: .approved)
        status.mergeable = .merged
        status.isOpen = false
        status.headSha = headSha
        appState.prStatus[sessionID] = status
        appState.pendingMergedPRs[sessionID] = PendingMergedPR(prURL: prURL, mergedAt: now)
        onPRStatusChanged?()
    }

    /// Type ``ManualMergePolicy/agentNotice(prNumber:prURL:branch:)`` into the
    /// session's agent (``notifyAgent(sessionID:key:text:)``). True only when
    /// it went now.
    func notifyAgentOfMerge(sessionID: UUID, prNumber: Int, prURL: String, branch: String) -> Bool {
        notifyAgent(
            sessionID: sessionID, key: "mergeNotice|\(prURL)",
            text: ManualMergePolicy.agentNotice(prNumber: prNumber, prURL: prURL, branch: branch)) == .sent
    }

    /// Type a one-line Crow notice into the session's agent, only when it is
    /// running and can take text now. A shell would run the line as a
    /// command, and a usage-limited agent loses it, so those get nothing: a
    /// notice is a courtesy, not a task. The merge notice above and a child's
    /// worktree takeover (crow#1833) use it.
    ///
    /// An SDK session (crow#1623) gets it as a queued message under `key`.
    /// It goes now, or behind Crow's older prompts (``AgentNoticeDelivery/sent``),
    /// or is held until its runner can take it: attached again, past a
    /// pending request or its usage limit (``AgentNoticeDelivery/queued``).
    /// A terminal session's agent gets it now or never.
    public func notifyAgent(sessionID: UUID, key: String, text: String) -> AgentNoticeDelivery {
        let terminal: SessionTerminal
        switch inputRoute(sessionID) {
        case .unavailable:
            return .notSent
        case .runtime:
            let held = sendOrHoldForRuntime(
                HeldPrompt(key: key, text: text, heldAt: Date()), sessionID: sessionID, origin: .mergeNotice)
            return held == nil || held == .queuedBehind ? .sent : .queued
        case .terminal(let managed):
            terminal = managed
        }
        guard delivery.canSend(terminal),
              appState.agentExitedTerminals[terminal.id] == nil,
              !isUsageLimited(sessionID) else { return .notSent }
        if let command = delivery.paneCommand(terminal), AgentReadiness.paneIsShell(command) { return .notSent }
        do {
            try delivery.deliver(terminal, text)
            return .sent
        } catch {
            CrowLog.info("[AutoRespond] Notice \(key) for session \(sessionID.uuidString) not delivered: \(error)")
            return .notSent
        }
    }
}

/// What became of a notice to a session's agent
/// (``AutoRespondCoordinator/notifyAgent(sessionID:key:text:)``).
public enum AgentNoticeDelivery: String, Sendable, Equatable {
    /// It went now, or queues behind Crow's older prompts for the session.
    case sent
    /// An SDK session that can't take a message now (its runner detached, a
    /// request pending, its usage limit) holds it, and gets it once it can.
    case queued
    /// It never reaches the agent: no running agent, a shell in the pane, a
    /// usage-limited terminal agent, a failed delivery.
    case notSent = "not_sent"
}
