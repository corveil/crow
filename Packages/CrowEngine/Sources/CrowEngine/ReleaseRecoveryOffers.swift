import CrowCore
import Foundation

// What the operator can choose, and approve, once a release went wrong
// (crow#2019). Pure, like the rest of `ReleaseApprovals`.

extension ReleaseApprovals {
    /// An approval that recovers a release, before it gets its id.
    struct Recovery {
        var kind: Kind
        var title: String
        var items: [String]
        var locks: [String]
        var since: Date
        var isNeeded: Bool
    }

    static func choices(
        _ record: ReleaseRecord, stage: ReleaseStage, current: ReleaseChoice.Kind?, isUnderWay: Bool, overtaken: Bool, quiet: Bool
    ) -> [Choice] {
        /// The id names the state it answers and how often it was answered, so
        /// a second click is the same choice, and one from an older page is none.
        func choice(_ kind: ReleaseChoice.Kind, _ title: String) -> Choice {
            let given = (record.choices ?? []).count { $0.kind == kind }
            return Choice(id: "\(kind.rawValue)-\(record.watch?.history.count ?? 0).\(given + 1)", kind: kind, title: title)
        }
        if quiet { return [choice(.keep, "Keep it")] }
        // One that still deploys is asked about, whatever came after it.
        guard record.isTagged, !isUnderWay, stage == .deploying || (!record.isClosed && !overtaken), stage != .rolledBack, stage != .unread
        else { return [] }
        let back = record.rollback == nil ? [choice(.rollback, "Roll back")] : []
        if stage == .halfRolledBack {
            let isOut = record.watch?.state.isOut == true || record.watch?.reason == .noLiveCheck
            return ([choice(.nextVersion, "Fix it in the next version")] + back + (isOut ? [choice(.test, "It is still live. Go on")] : []))
                .filter { $0.kind != current }
        }
        let all: [Choice] = switch record.watch?.state {
        case .failedBeforeDeploy, .publishFailed: [choice(.nextVersion, "Fix it in the next version")]
        case .deployFailed:
            [choice(.nextVersion, "Fix it in the next version")] + back
        case .liveWithFailedCheck, .publishedWithFailedCheck: [choice(.look, "Look into it"), choice(.test, "Go on to Test")]
        case .cantTell where record.watch?.reason != .noLiveCheck: [choice(.wait, "Keep waiting")]
        default: []
        }
        return all.filter { $0.kind != current }
    }

    static func recovery(
        _ record: ReleaseRecord, stage: ReleaseStage, choice: ReleaseChoice.Kind?, lane: [ReleaseLane.Lock],
        publishes: Bool, now: Date
    ) -> [Recovery] {
        guard let watch = record.watch, stage != .unread else { return [] }
        let lane = lane.map(\.words)
        let isUnderWay = record.isRerunning(at: now) || record.openRollback != nil
        var found: [Recovery] = []

        if stage == .failed, let run = record.run {
            var locks = lane
            if run.status != "completed" { locks.append("The run hasn't ended yet") }
            if run.status == "completed", run.conclusion == "success" {
                locks.append("This run passed. The job that failed is in another one: run that one again on GitHub")
            }
            let red = watch.redJobs.filter { $0.known == nil && $0.workflow == run.workflow }
                .map { "It failed: '\($0.job)' in \($0.workflow)" }
            found.append(Recovery(
                kind: .rerun, title: "Run again",
                items: ["Run the failed jobs of \(name(run)) again", "The tag stays where it is"]
                    + (watch.state == .deployFailed ? ["It failed: the deploy job"] : []) + red,
                locks: locks, since: watch.since, isNeeded: false))
        }

        let isGoing = watch.state == .running || (watch.state == .cantTell && watch.reason == .runOverdue)
        if isGoing, !isUnderWay, let run = record.run, run.status != "completed", !record.deployStarted,
           record.openCancel.map({ $0.outcome != nil && now.timeIntervalSince($0.startedAt) >= ReleaseRunner.lostFor }) ?? true {
            found.append(Recovery(
                kind: .cancelRun, title: "Cancel the run", items: ["Cancel \(name(run))"
                    + (publishes ? ". What it has published by then stays" : ", before it changes production")],
                locks: [], since: run.startedAt ?? watch.since, isNeeded: false))
        }

        // Nothing reached production before the deploy, so there is nothing to
        // take back.
        let mayHaveChanged = watch.state == .deployFailed || [.out, .unclear, .halfRolledBack].contains(stage)
        if mayHaveChanged, !isUnderWay, let rollback = record.rollback {
            found.append(Recovery(
                kind: .rollback, title: "Roll back", items: rollback.commands, locks: lane, since: rollback.at,
                isNeeded: choice == .rollback || (choice == nil && rollback.at >= watch.since)))
        }
        return found
    }

    private static func name(_ run: ReleaseRun) -> String {
        "run \(run.id)\(run.workflow.map { " of \($0)" } ?? ""), attempt \(run.attempt ?? 1)"
    }

    /// How the last of them went, for the card.
    static func report(_ record: ReleaseRecord) -> String? {
        guard let action = record.actions.last(where: { $0.kind != ReleaseAction.tag }) else { return nil }
        let what = switch action.kind {
        case ReleaseAction.rerun: "Run again"
        case ReleaseAction.cancelRun: "Cancel the run"
        default: "Roll back"
        }
        return "\(what): \(words(action).lowercasedFirst)\(action.detail.map { ". \($0)" } ?? "")"
    }

    /// What became of an approved action other than a tag, in words.
    static func words(_ action: ReleaseAction) -> String {
        switch action.kind {
        case ReleaseAction.rerun:
            switch action.outcome.flatMap(ReleaseAction.RerunOutcome.init) {
            case .started: "GitHub runs the failed jobs again"
            case .outside: "It was run again outside this card"
            case .notDone: "Nothing was run again"
            case nil: "GitHub is being asked"
            }
        case ReleaseAction.cancelRun:
            switch action.outcome.flatMap(ReleaseAction.CancelOutcome.init) {
            case .asked: "GitHub was asked to cancel it"
            case .stopped: "It stopped before the deploy"
            case .partway: "It stopped, and how far it got isn't known"
            case .tooLate: "It was too late"
            case .notDone: "It wasn't cancelled"
            case .lost: "What came of it isn't known"
            case nil: "GitHub is being asked"
            }
        default:
            switch action.outcome.flatMap(ReleaseAction.RollbackOutcome.init) {
            case .done: "The session ran it, and says it is rolled back"
            case .failed: "The session ran it, and says it failed"
            case .unreported: "How far it got isn't known"
            case nil: "How it went isn't known"
            }
        }
    }
}
