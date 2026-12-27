import CrowCore
import Foundation

/// Where a release stands for whoever wants to act on it, or to deploy after it
/// (crow#2019, ADR 0046). Worked out from the record alone, so the card, an
/// approval that comes in, a lane and a restarted `crowd` can't disagree.
enum ReleaseStage: Equatable {
    /// Not tagged, and nothing is about to tag it.
    case planned
    /// Its tag was approved, is being pushed, or was pushed and not seen yet.
    case tagging
    /// Crow pushed its tag, and a read of GitHub showed that it isn't there any
    /// more. Whether it started something isn't known.
    case tagGone
    /// Its tag was pushed, or its run started again, and GitHub couldn't be
    /// read since. It may be deploying.
    case unread
    /// The deploy goes on, or may: production can change at any moment.
    case deploying
    case failed
    /// The deploy job is over or never came, and what is live isn't known.
    case unclear
    /// It is out, or as far out as Crow can tell.
    case out
    /// Its roll-back is done.
    case rolledBack
    /// Its roll-back failed or was never reported, so what production runs
    /// isn't known.
    case halfRolledBack
}

enum ReleaseRecovery {
    /// How long a tag that was pushed, or the new attempt of a run that was
    /// started again, may take to show on GitHub.
    static let showsWithin: TimeInterval = 10 * 60
    /// "Keep waiting" counts for this long. Then the card asks again.
    static let waitsFor: TimeInterval = 60 * 60
    /// A plan nothing happened to for this long is asked about, once.
    static let quietFor: TimeInterval = 7 * 24 * 3600
    /// GitHub couldn't be reached for this long: nobody knows how it went.
    static let unreachableFor: TimeInterval = 24 * 3600
    /// How long a release that was rolled back is still looked at: someone may
    /// run it again on GitHub.
    static let watchesRollbackFor: TimeInterval = 24 * 3600
}

extension ReleaseRecord {
    /// The tag is on GitHub at the planned commit.
    var isTagged: Bool { watch?.tag?.commit == commit }

    func lastAction(_ kind: String) -> ReleaseAction? { actions.last { $0.kind == kind } }

    // MARK: Under way

    /// GitHub was asked to run the failed jobs again, and the new attempt
    /// hasn't shown yet. What Crow saw of the run is about the old one.
    func isRerunning(at now: Date) -> Bool {
        guard let action = unshownRerun else { return false }
        return action.outcome == nil || action.isJustDone(at: now)
    }

    /// The run again whose new attempt hasn't shown, unless nothing came of it.
    private var unshownRerun: ReleaseAction? {
        guard let action = lastAction(ReleaseAction.rerun), action.outcome != ReleaseAction.RerunOutcome.notDone.rawValue,
              action.unseenAt == nil, action.run == run?.id, (run?.attempt ?? 1) <= (action.attempt ?? 1) else { return nil }
        return action
    }

    /// The tag that went to GitHub and isn't seen there: not yet, or not any
    /// more.
    private var unshownTag: ReleaseAction? {
        guard !isTagged, watch?.tag == nil, let action = tagAction,
              [ReleaseAction.TagOutcome.pushed.rawValue, ReleaseAction.TagOutcome.outside.rawValue].contains(action.outcome) else { return nil }
        return action
    }

    /// Since when GitHub couldn't be read, while the release is ``ReleaseStage/unread``.
    var unreadSince: Date? { (isTagged ? unshownRerun : unshownTag).map { $0.finishedAt ?? $0.startedAt } }

    /// GitHub couldn't be read for so long that waiting may be in vain.
    func isLongUnread(at now: Date) -> Bool {
        stage(at: now) == .unread && unreadSince.map { now.timeIntervalSince($0) >= ReleaseRecovery.unreachableFor } == true
    }

    /// GitHub was read, and it shows neither the tag nor the new attempt.
    /// - Parameter began: when the read began. One from before they can have
    ///   shown says nothing.
    mutating func noteUnseen(readRun: Bool, began: Date, at now: Date) {
        guard let action = isTagged ? (readRun ? unshownRerun : nil) : unshownTag, action.unseenAt == nil, action.outcome != nil,
              !action.isJustDone(at: began), let index = actions.firstIndex(where: { $0.id == action.id }) else { return }
        actions[index].unseenAt = now
    }

    /// The cancel that was asked for, while the run hasn't ended.
    var openCancel: ReleaseAction? {
        guard let action = lastAction(ReleaseAction.cancelRun),
              action.outcome == nil || action.outcome == ReleaseAction.CancelOutcome.asked.rawValue else { return nil }
        return action
    }

    /// The approved roll-back whose end the session hasn't reported.
    var openRollback: ReleaseApproval? {
        approvals.last { $0.kind == ReleaseApproval.Kind.rollback.rawValue && $0.ended == nil && $0.used == nil }
    }

    /// The last roll-back that was run, unless the run was started again since,
    /// here or on GitHub, or still deployed when it was reported.
    var rollbackAction: ReleaseAction? {
        guard let action = actions.last(where: { action in
            action.kind == ReleaseAction.rollback
                || (action.kind == ReleaseAction.rerun && action.outcome != ReleaseAction.RerunOutcome.notDone.rawValue)
        }), action.kind == ReleaseAction.rollback, action.duringDeploy != true else { return nil }
        if let run, action.isBefore(run: run.id, attempt: run.attempt ?? 1, startedAt: run.startedAt) { return nil }
        return action
    }

    var lastRollback: ReleaseAction.RollbackOutcome? {
        rollbackAction?.outcome.flatMap(ReleaseAction.RollbackOutcome.init)
    }

    /// The last roll-back failed or was never reported, and the operator hasn't
    /// said since that this version is still live.
    var isHalfRolledBack: Bool {
        guard lastRollback == .failed || lastRollback == .unreported, let ended = rollbackAction?.finishedAt else { return false }
        return choices?.contains { $0.kind == .test && $0.at >= ended } != true
    }

    /// Closed, unless its deploy failed after that: then it is open again.
    var isClosed: Bool {
        guard let closed else { return false }
        return watch.map { $0.state.isFailure && $0.since > closed.at } != true
    }

    /// Whether it is still looked at because of a roll-back.
    func isWatchedAfterRollback(at now: Date) -> Bool {
        guard let ended = rollbackAction?.finishedAt else { return false }
        return now.timeIntervalSince(ended) < ReleaseRecovery.watchesRollbackFor
    }

    func stage(at now: Date) -> ReleaseStage {
        guard isTagged else {
            if countingTag != nil || isPushing { return .tagging }
            guard let action = unshownTag else { return .planned }
            // Only a read that didn't find it says that it is gone.
            if action.unseenAt != nil { return .tagGone }
            return action.isJustDone(at: now) ? .tagging : .unread
        }
        if isRerunning(at: now) || openRollback != nil { return .deploying }
        if unshownRerun != nil { return .unread }
        // What Crow sees of a deploy goes before what was reported.
        let stage = watchedStage(at: now)
        if stage == .deploying { return stage }
        if lastRollback == .done { return .rolledBack }
        return isHalfRolledBack && (stage == .out || stage == .unclear) ? .halfRolledBack : stage
    }

    /// The stage as the watcher saw it, whatever was done about it since.
    private func watchedStage(at now: Date) -> ReleaseStage {
        switch watch?.state {
        case .planned, .taggedElsewhere, .tagged, .running, nil: return .deploying
        case .failedBeforeDeploy, .deployFailed, .publishFailed: return .failed
        case .live, .liveWithFailedCheck, .published, .publishedWithFailedCheck, .nothingToDeploy: return .out
        case .cantTell:
            switch watch?.reason {
            case .githubUnreachable:
                let since = watch?.since ?? now
                return now.timeIntervalSince(since) < ReleaseRecovery.unreachableFor ? .deploying : .unclear
            case .runOverdue, nil: return .deploying
            // The job passed, and only the session's agent can look further.
            case .noLiveCheck: return .out
            case .noRecipe, .runNotStarted, .noDeployJob, .deploySkipped, .urlNotAllowed, .notSeenLive, .notPublished: return .unclear
            }
        }
    }

    // MARK: Choices

    /// What the operator chose about the state it is in now; nil once that has
    /// moved on, the run was started again, or the wait is over.
    func choice(at now: Date) -> ReleaseChoice.Kind? {
        guard let watch, let choice = choices?.last(where: { $0.kind != .keep }), choice.since == watch.since else { return nil }
        // Something was done about it since, and it is in the same state again.
        if actions.contains(where: { action in
            switch action.kind {
            case ReleaseAction.rerun: action.outcome != ReleaseAction.RerunOutcome.notDone.rawValue && action.startedAt >= choice.at
            case ReleaseAction.rollback: action.startedAt >= choice.at
            default: false
            }
        }) { return nil }
        if choice.kind == .wait, now.timeIntervalSince(choice.at) >= ReleaseRecovery.waitsFor { return nil }
        return choice.kind
    }

    /// Since when nothing happened to a plan that was quiet for a week; nil
    /// when it wasn't, or when the operator said to keep it.
    func quietSince(at now: Date) -> Date? {
        guard stage(at: now) == .planned, watch?.tag == nil, stopped == nil, choices?.contains(where: { $0.kind == .keep }) != true
        else { return nil }
        let cleared = holds.compactMap(\.cleared?.at) + questions.compactMap(\.cleared?.at)
        let asked = holds.map(\.at) + questions.map(\.at) + (reads ?? []).map(\.at) + (notes ?? []).map(\.at)
        let done = approvals.flatMap { [$0.at, $0.ended?.at].compactMap { $0 } } + actions.flatMap { [$0.startedAt, $0.finishedAt].compactMap { $0 } }
        let last = (cleared + asked + done + tests.compactMap(\.at) + (findings ?? []).map(\.at)).reduce(plannedAt, max)
        return now.timeIntervalSince(last) >= ReleaseRecovery.quietFor ? last : nil
    }

    // MARK: Later releases

    /// Whether `other` took over: a version of the same series that was tagged
    /// after this one. While this one isn't tagged, one that was planned later
    /// and is tagged. The card, its buttons and the lane all go by this.
    func isOvertaken(by other: ReleaseRecord) -> Bool {
        guard isInSeries(with: other), other.isTagged, let theirs = other.watch?.tag?.seenAt else { return false }
        guard isTagged, let mine = watch?.tag?.seenAt else { return other.createdAt > createdAt }
        if other.id == id { return false }
        return (theirs, other.createdAt) > (mine, createdAt)
    }

    /// Whether both are versions of the same thing: `v1.0` and `v1.1` are, and
    /// `web-v1.1` is another.
    func isInSeries(with other: ReleaseRecord) -> Bool {
        repo == other.repo && ReleaseID.series(of: version) == ReleaseID.series(of: other.version)
    }

    // MARK: What it leaves

    var openTests: [ReleaseTest] { tests.filter(\.isOpen) }
    /// What tests made in production and nobody cleaned up yet.
    var leftObjects: [ReleaseObject] { (objects ?? []).filter { $0.cleanedAt == nil } }

    /// The deploy job started, so cancelling the run is too late.
    var deployStarted: Bool { !(["queued", "waiting", "pending", "requested"] as [String?] + [nil]).contains(run?.deployStatus) }
}

extension ReleaseAction {
    /// So short ago that GitHub may not show it yet.
    func isJustDone(at now: Date) -> Bool { now.timeIntervalSince(finishedAt ?? startedAt) < ReleaseRecovery.showsWithin }

    /// Whether this attempt of a run started after what the action was about.
    func isBefore(run: Int, attempt: Int, startedAt: Date?) -> Bool {
        run == self.run ? attempt > (self.attempt ?? 1) : (startedAt ?? .distantFuture) > self.startedAt
    }
}

// MARK: - A cancel, as the run ended

extension ReleaseRecord {
    /// Notes that the last roll-back was reported while the deploy still goes on.
    mutating func noteRollbackDuringDeploy(at now: Date) {
        guard let back = rollbackAction, watchedStage(at: now) == .deploying,
              let index = actions.firstIndex(where: { $0.id == back.id }) else { return }
        actions[index].duringDeploy = true
        actions[index].detail = [back.detail, "The deploy was still going, so it doesn't count"].compactMap { $0 }.joined(separator: ". ")
    }

    /// Writes down how a cancel ended, once the run did. Only the run says:
    /// GitHub takes the request, and can still be too late.
    /// - Parameter publishes: the repo has no deploy job, so nothing tells when
    ///   the run began to change what users get.
    mutating func settleCancel(publishes: Bool, at now: Date) {
        guard let open = openCancel, let index = actions.firstIndex(where: { $0.id == open.id }), let run, let watch,
              run.id == open.run || open.outcome != nil else { return }
        let outcome: ReleaseAction.CancelOutcome, detail: String
        if run.id != open.run {
            (outcome, detail) = (.lost, "Another run of the tag started since")
        } else if (run.attempt ?? 1) > (open.attempt ?? 1) {
            (outcome, detail) = (.notDone, "The run was started again meanwhile")
        } else if run.status != "completed" {
            return
        } else if watch.state == .deployFailed || watch.state.isOut
                    || [.notSeenLive, .urlNotAllowed, .noLiveCheck].contains(watch.reason) {
            let how = run.deployConclusion == "cancelled" ? ". It was cancelled partway" : ""
            (outcome, detail) = (.tooLate, publishes ? "It was out before the run stopped" : "The run didn't stop before the deploy job started\(how)")
        } else if watch.state == .failedBeforeDeploy {
            let who = run.conclusion == "cancelled" ? "GitHub stopped the run" : "The run ended by itself"
            (outcome, detail) = (.stopped, "\(who) before the deploy job started")
        } else if run.conclusion == "cancelled" {
            (outcome, detail) = (.partway, (publishes ? "Some of it may be published already" : "GitHub stopped the run") + ". \(watch.detail)")
        } else {
            (outcome, detail) = (.tooLate, "The run had ended by itself. \(watch.detail)")
        }
        actions[index].outcome = outcome.rawValue
        actions[index].detail = detail
        actions[index].finishedAt = now
        tell("Cancelling the run of \(id): \(detail.lowercasedFirst). Don't run it again yourself: the card asks the operator.", at: now)
    }
}

extension ReleaseWatch.State {
    /// The version is out.
    var isOut: Bool {
        switch self {
        case .live, .liveWithFailedCheck, .published, .publishedWithFailedCheck, .nothingToDeploy: true
        default: false
        }
    }

    var isPublish: Bool { [.published, .publishedWithFailedCheck, .publishFailed].contains(self) }

    var isFailure: Bool { [.failedBeforeDeploy, .deployFailed, .publishFailed].contains(self) }
}

extension String {
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}
