import Foundation
import CrowCore
import CrowProvider

// MARK: - Manual direct merge (CROW-1598)

extension AutoRespondCoordinator {
    /// The provider whose code backend serves `session`: `codeProvider ??
    /// provider` (ADR 0005, #420), GitHub when unset or when that provider
    /// has no code surface (Jira). The one rule `resolveCodeBackend` and the
    /// web's `can_direct_merge` both use.
    public nonisolated static func codeProvider(for session: Session?) -> Provider {
        let provider = session?.codeProvider ?? session?.provider ?? .github
        return provider == .jira ? .github : provider
    }

    /// Whether **Merge PR** merges `session`'s PR through the daemon instead
    /// of prompting its agent: its code backend has `.directMerge` (GitHub
    /// today; GitLab keeps the prompt).
    public nonisolated static func supportsDirectMerge(session: Session?) -> Bool {
        ProviderManager.codeCapabilities(for: codeProvider(for: session)).contains(.directMerge)
    }

    /// Whether the session with `sessionID` merges directly.
    public func supportsDirectMerge(sessionID: UUID) -> Bool {
        Self.supportsDirectMerge(session: appState.sessions.first(where: { $0.id == sessionID }))
    }

    /// Merge the session's PR through its code backend, without the agent
    /// (CROW-1598). Re-reads the PR, applies ``ManualMergePolicy``, then
    /// merges pinned to the head it read (`expectedHeadSha`, the head the
    /// operator was shown, when given). A `BEHIND` PR gets its branch updated
    /// instead. After a merge, a running agent is told its branch is gone.
    ///
    /// Needs no terminal and no running agent: that's the point. A refusal or
    /// failure changes nothing on the host, and the caller can offer the
    /// prompt path (``dispatchManual(action:sessionID:)``) instead.
    public func mergePRDirectly(sessionID: UUID, expectedHeadSha: String?) async -> ManualMergeResult {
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

        switch ManualMergePolicy.decide(
            snapshot, expectedHeadSha: expectedHeadSha,
            canUpdateBranch: backend.capabilities.contains(.updateBranch)) {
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
            let notified = notifyAgentOfMerge(
                sessionID: sessionID, prNumber: snapshot.number, prURL: prURL, branch: snapshot.headRefName)
            return .merged(prNumber: snapshot.number, method: method, agentNotified: notified)
        }
    }

    /// Type ``ManualMergePolicy/agentNotice(prNumber:prURL:branch:)`` into the
    /// session's agent, only when it is running and can take text now. A
    /// shell would run the line as a command, and a usage-limited agent loses
    /// it, so those get nothing: the notice is a courtesy, not a task.
    ///
    /// An SDK session (crow#1623) gets it as a queued message, held like any
    /// Crow prompt until its runner can take it. True only when it went now.
    func notifyAgentOfMerge(sessionID: UUID, prNumber: Int, prURL: String, branch: String) -> Bool {
        let terminal: SessionTerminal
        switch inputRoute(sessionID) {
        case .unavailable:
            return false
        case .runtime:
            let notice = ManualMergePolicy.agentNotice(prNumber: prNumber, prURL: prURL, branch: branch)
            let held = sendOrHoldForRuntime(
                HeldPrompt(key: "mergeNotice|\(prURL)", text: notice, heldAt: Date()),
                sessionID: sessionID, origin: .mergeNotice)
            return held == nil || held == .queuedBehind
        case .terminal(let managed):
            terminal = managed
        }
        guard delivery.canSend(terminal),
              appState.agentExitedTerminals[terminal.id] == nil,
              !isUsageLimited(sessionID) else { return false }
        if let command = delivery.paneCommand(terminal), AgentReadiness.paneIsShell(command) { return false }
        do {
            try delivery.deliver(terminal, ManualMergePolicy.agentNotice(prNumber: prNumber, prURL: prURL, branch: branch))
            return true
        } catch {
            CrowLog.info("[QuickAction] Merge notice for session \(sessionID.uuidString) not delivered: \(error)")
            return false
        }
    }
}
