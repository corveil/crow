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

// MARK: - The same question for the stuck reasons (crow#1928)

extension IssueTracker {
    /// The reasons of `list_stuck_sessions` that come from a session's PR.
    public static let prStuckReasons: Set<String> = [
        "checks_failing", "auto_merge_stuck", "auto_rebase_stuck", "waiting_on_input",
    ]

    /// The stuck reasons whose absence says nothing yet about `session`,
    /// because crowd hasn't worked them out since it started. The live-state
    /// push sends no list that lacks one: Corveil reads it as final.
    ///
    /// Only the first answer after a start is waited for. Once a reason was
    /// known, either way, a later attempt or a busy agent doesn't hold back
    /// what else changed on the PR. Reading it records that.
    public func unsettledStuckReasons(for session: Session) -> [String] {
        guard let link = appState.links(for: session.id).first(where: { $0.linkType == .pr }) else { return [] }
        var unsettled: Set<String> = []
        for (kind, why) in unsettledNeeds(for: session) {
            guard let reason = Self.stuckReason(for: kind) else { continue }
            if why == .unread {
                unsettled.formUnion([reason, "checks_failing"])
            } else if !holdsVerdict(kind, sessionID: session.id) {
                unsettled.insert(reason)
            }
        }
        var known = stuckReasonsKnown[session.id].flatMap { $0.prURL == link.url ? $0.reasons : nil } ?? []
        known.formUnion(Self.prStuckReasons.subtracting(unsettled))
        stuckReasonsKnown[session.id] = (link.url, known)
        return unsettled.subtracting(known).sorted()
    }

    /// The reason `MCPToolCatalog.stuckReasons` gives for a need.
    private static func stuckReason(for kind: SessionNeedKind) -> String? {
        switch kind {
        case .mergeBlocked: "auto_merge_stuck"
        case .rebaseStuck: "auto_rebase_stuck"
        case .mergeAsk, .reviewStopped: "waiting_on_input"
        default: nil
        }
    }

    /// Whether Crow has something to say about the need now, so the row's
    /// reasons already reflect it even while Crow goes on trying.
    private func holdsVerdict(_ kind: SessionNeedKind, sessionID: UUID) -> Bool {
        switch kind {
        case .mergeBlocked: appState.autoMergeState[sessionID] != nil
        case .rebaseStuck: appState.autoRebaseState[sessionID] != nil
        case .mergeAsk: appState.mergeAsks[sessionID] != nil
        case .reviewStopped: appState.reviewPromptStops[sessionID] != nil
        default: false
        }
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
        if judgedWithoutVerdict.contains(session.id) { return nil }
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
