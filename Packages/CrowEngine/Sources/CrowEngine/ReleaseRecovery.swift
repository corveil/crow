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
    /// The deploy goes on, or may: production can change at any moment.
    case deploying
    case failed
    /// The deploy job is over or never came, and what is live isn't known.
    case unclear
    /// It is out, or as far out as Crow can tell.
    case out
    /// Its roll-back is done.
    case rolledBack
}

enum ReleaseRecovery {
    /// How long a run that was started again may take to show its new attempt.
    static let rerunShowsWithin: TimeInterval = 10 * 60
    /// "Keep waiting" counts for this long. Then the card asks again.
    static let waitsFor: TimeInterval = 60 * 60
    /// A plan nothing happened to for this long is asked about, once.
    static let quietFor: TimeInterval = 7 * 24 * 3600
}

extension ReleaseRecord {
    /// The tag is on GitHub at the planned commit.
    var isTagged: Bool { watch?.tag?.commit == commit }

    func lastAction(_ kind: String) -> ReleaseAction? { actions.last { $0.kind == kind } }

    // MARK: Under way

    /// GitHub was asked to run the failed jobs again, and the new attempt
    /// hasn't shown yet. What Crow saw of the run is about the old one.
    func isRerunning(at now: Date) -> Bool {
        guard let action = lastAction(ReleaseAction.rerun), action.run == run?.id,
              (run?.attempt ?? 1) <= (action.attempt ?? 1) else { return false }
        switch action.outcome.flatMap(ReleaseAction.RerunOutcome.init) {
        case nil: return true
        case .started, .outside:
            return now.timeIntervalSince(action.finishedAt ?? action.startedAt) < ReleaseRecovery.rerunShowsWithin
        case .notDone: return false
        }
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

    /// The last roll-back that was run, unless the run was started again since.
    var lastRollback: ReleaseAction.RollbackOutcome? {
        guard let action = actions.last(where: { action in
            action.kind == ReleaseAction.rollback
                || (action.kind == ReleaseAction.rerun && action.outcome != ReleaseAction.RerunOutcome.notDone.rawValue)
        }), action.kind == ReleaseAction.rollback else { return nil }
        return action.outcome.flatMap(ReleaseAction.RollbackOutcome.init)
    }

    func stage(at now: Date) -> ReleaseStage {
        guard isTagged else {
            let settled = tagAction?.outcome.flatMap(ReleaseAction.TagOutcome.init)
            let onItsWay = watch?.tag == nil && (settled == .pushed || settled == .outside)
            return countingTag != nil || isPushing || onItsWay ? .tagging : .planned
        }
        if isRerunning(at: now) || openRollback != nil { return .deploying }
        if lastRollback == .done { return .rolledBack }
        switch watch?.state {
        case .planned, .taggedElsewhere, .tagged, .running, nil: return .deploying
        case .failedBeforeDeploy, .deployFailed, .publishFailed: return .failed
        case .live, .liveWithFailedCheck, .published, .publishedWithFailedCheck, .nothingToDeploy: return .out
        case .cantTell:
            switch watch?.reason {
            case .githubUnreachable, .runOverdue, nil: return .deploying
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

    /// Whether `other` was tagged after this one. While this one isn't tagged,
    /// whether it was planned later and is tagged.
    func isOvertaken(by other: ReleaseRecord) -> Bool {
        guard other.isTagged, let theirs = other.watch?.tag?.seenAt else { return false }
        guard isTagged, let mine = watch?.tag?.seenAt else { return other.createdAt > createdAt }
        if other.id == id { return false }
        return (theirs, other.createdAt) > (mine, createdAt)
    }

    /// Whether both are versions of the same thing: `v1.0` and `v1.1` are, and
    /// `web-v1.1` is another.
    func isInSeries(with other: ReleaseRecord) -> Bool {
        guard repo == other.repo, let mine = try? ReleaseID(repo: repo, version: version),
              let theirs = try? ReleaseID(repo: other.repo, version: other.version) else { return false }
        return mine.tagPattern == theirs.tagPattern
    }

    // MARK: What it leaves

    var openTests: [ReleaseTest] { tests.filter(\.isOpen) }
    /// What tests made in production and nobody cleaned up yet.
    var leftObjects: [ReleaseObject] { (objects ?? []).filter { $0.cleanedAt == nil } }

    /// The deploy job started, so cancelling the run is too late.
    var deployStarted: Bool { !(["queued", "waiting", "pending", "requested"] as [String?] + [nil]).contains(run?.deployStatus) }
}

// MARK: - A cancel, as the run ended

extension ReleaseRecord {
    /// Writes down how a cancel ended, once the run did. Only the run says:
    /// GitHub takes the request, and can still be too late.
    mutating func settleCancel(at now: Date) {
        guard let open = openCancel, let index = actions.firstIndex(where: { $0.id == open.id }), let run, let watch,
              run.id == open.run else { return }
        let outcome: ReleaseAction.CancelOutcome, detail: String
        let what = watch.state.isPublish ? "publishing" : "the deploy job"
        if (run.attempt ?? 1) > (open.attempt ?? 1) {
            (outcome, detail) = (.notDone, "The run was started again meanwhile")
        } else if run.status != "completed" {
            return
        } else if watch.state == .deployFailed || watch.state.isOut
                    || [.notSeenLive, .urlNotAllowed, .noLiveCheck].contains(watch.reason) {
            let how = run.deployConclusion == "cancelled" ? ". It was cancelled partway" : ""
            (outcome, detail) = (.tooLate, "The run didn't stop before \(what) started\(how)")
        } else if run.conclusion == "cancelled" {
            (outcome, detail) = (.stopped, "GitHub stopped the run before \(what) started")
        } else {
            (outcome, detail) = (.stopped, "The run ended by itself before \(what) started")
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
