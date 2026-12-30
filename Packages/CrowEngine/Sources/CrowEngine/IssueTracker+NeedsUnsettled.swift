import CrowCore
import Foundation

// MARK: - What a PR need's absence means (crow#1987)

/// Why Crow can't say yet that a session doesn't need the operator for
/// something. The PR verdicts behind ``SessionNeeds`` live in memory, so after
/// a crowd restart each is missing until Crow works it out again: a rebase
/// held up by a dirty worktree takes about 15 minutes to read as stuck.
public enum NeedUnsettled: Sendable, Equatable {
    /// Crow hasn't read the PR since it started.
    case unread
    /// Crow is trying what it may have to give up on.
    case trying
    /// It was read, and something that decides it wasn't.
    case undecided
}

extension IssueTracker {
    /// The needs whose absence says nothing yet about `session`, and why. One
    /// that isn't here and isn't in ``SessionNeeds/needs(for:appState:config:paneCommands:now:)``
    /// is known not to be so.
    public func unsettledNeeds(for session: Session) -> [SessionNeedKind: NeedUnsettled] {
        var out: [SessionNeedKind: NeedUnsettled] = [:]
        // Crow never offers a Manager a second PR, rebases its branch or
        // prompts it about a review (crow#2089), so those are known not to be.
        if !session.isManager, !reconciler.secondPRsRead { out[.secondPR] = .unread }
        guard let link = appState.links(for: session.id).first(where: { $0.linkType == .pr }) else { return out }
        // In memory, and written by every poll that has the PR.
        guard let status = previousPRStatus[session.id] else {
            let kinds: [SessionNeedKind] = session.isManager
                ? [.mergeAsk, .mergeBlocked] : [.mergeAsk, .mergeBlocked, .rebaseStuck, .reviewStopped]
            for kind in kinds { out[kind] = .unread }
            return out
        }
        guard status.isOpen, !status.isMerged else { return out }
        let headKey = "\(link.url)\n\(status.headSha ?? "")"
        out[.rebaseStuck] = autoRebase.unsettled(session: session, prURL: link.url, headKey: headKey)
        out[.mergeBlocked] = autoMerge.unsettled(
            session: session, prURL: link.url, headKey: headKey, mergeable: status.mergeable)
        if autonomy(for: session)?.mode == .ask, !mergeAsksDecided.contains(link.url) { out[.mergeAsk] = .undecided }
        if !session.isManager, prStatus.stopsPrompting(status, prURL: link.url) { out[.reviewStopped] = .undecided }
        return out
    }
}

extension AutoRebaseController {
    /// Whether the watcher is still working towards a verdict on this head: an
    /// attempt runs, one is due again, or auto-merge is updating the branch
    /// first.
    func unsettled(session: Session, prURL: String, headKey: String) -> NeedUnsettled? {
        guard owner.autoRebaseAndResolveConflictsProvider(), Self.sessionEligibleForAutoRebase(session)
        else { return nil }
        let failures = autoRebaseFailureCounts[headKey] ?? 0
        let trying = autoRebaseInFlight.contains(prURL) || autoRebaseDeferrals[headKey] != nil
            || (failures > 0 && Self.shouldRetryFailedRebase(failureCount: failures))
            || owner.autoMerge.updatingBranch(prURL: prURL, headKey: headKey)
        return trying ? .trying : nil
    }
}

extension AutoMergeController {
    /// Whether the watcher is still working towards a verdict on this head: an
    /// attempt runs or is due again, GitHub hasn't worked out whether the PR
    /// merges, or nothing has judged the PR yet.
    func unsettled(
        session: Session, prURL: String, headKey: String, mergeable: PRStatus.MergeStatus
    ) -> NeedUnsettled? {
        guard owner.autoMergeWatcherEnabledProvider(), Self.sessionEligibleForAutoMerge(session),
              owner.autonomy(for: session)?.mode == .ship else { return nil }
        if attemptsRunning.contains(prURL) || mergeFailureCounts[headKey] != nil { return .trying }
        return mergeable == .unknown || appState.autoMergeState[session.id] == nil ? .undecided : nil
    }

    /// `gh pr update-branch` runs on this head, or failed and is due again.
    func updatingBranch(prURL: String, headKey: String) -> Bool {
        guard owner.autoMergeWatcherEnabledProvider() else { return false }
        let failures = autoUpdateBranchFailureCounts[headKey] ?? 0
        return attemptsRunning.contains(prURL)
            || (failures > 0 && Self.shouldRetryFailedUpdateBranch(failureCount: failures))
    }
}
