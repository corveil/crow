import CrowCore
import CrowIPC
import Foundation

/// A release as its card shows it (crow#2017): four steps, where it stands in
/// a few words, what production serves, and whether it waits on the operator.
///
/// Worked out here and not in the web page, so the card in the session, the
/// Inbox and `crow release show` can't disagree. Pure: the same record at the
/// same time gives the same card. It says nothing about AWS: which sessions
/// wait on a sign-in is ``AWSSignInService``'s, and the page puts the two
/// together.
struct ReleaseCard: Equatable {
    /// How a step stands. The page gives each its own sign and word, so colour
    /// is never the only one.
    enum Mark: String, CaseIterable {
        case done
        /// Done, and something about it needs a look.
        case flawed
        /// Under way.
        case now
        /// Waits on the operator.
        case waits
        /// Stopped on purpose, or behind another release.
        case held
        case problem
        case unknown
        case later
    }

    struct Step: Equatable {
        var key: String
        var label: String
        var mark: Mark
        var text: String
        /// When it was done, or failed.
        var at: Date?
    }

    struct Waits: Equatable {
        var text: String
        var since: Date
    }

    var steps: [Step]
    /// Where the release stands, in a few words.
    var headline: String
    /// What production serves; nil before the tag, and for a repo that
    /// publishes instead of deploying.
    var production: String?
    /// What the operator has to do or decide; nil when it waits for nobody, or
    /// for something else.
    var waits: Waits?
    /// Nothing more is expected to happen to it.
    var finished: Bool
    let approvals: ReleaseApprovals?
    /// The checks that wait for a date, on the wire (crow#2021).
    let later: JSONValue
    /// One of them needs the operator, so the card has to show somewhere even
    /// when the release's session is gone.
    let laterWaits: Bool

    // MARK: - Working it out

    /// A look that shows the old version is normal just after a deploy.
    static let slowToShow: TimeInterval = 15 * 60
    private static let unreadable = "GitHub couldn't be read for a day. Look at the run, then close it or wait"

    /// - Parameters:
    ///   - waitsFor: the releases it waits for that aren't live.
    ///   - freedAt: when the last release it waited for was live.
    ///   - others: the repo's other releases.
    ///   - approvals: what can be approved on it (crow#2018); nil while the
    ///     trial is off.
    init(
        _ record: ReleaseRecord, recipe: ReleaseRecipe?, waitsFor: [String], freedAt: Date?, others: [ReleaseRecord],
        approvals: ReleaseApprovals? = nil, now: Date
    ) {
        let facts = Facts(
            record, recipe: recipe, waitsFor: waitsFor, freedAt: freedAt, others: others, approvals: approvals, now: now)
        self.approvals = approvals
        steps = [facts.plan, facts.tag, facts.deploy, facts.test]
        headline = facts.headline
        production = facts.production
        waits = facts.waits
        finished = facts.finished
        later = record.laterJSON(at: now)
        laterWaits = approvals != nil && !record.laterNeeds(at: now).isEmpty
    }

    private struct Facts {
        let record: ReleaseRecord
        let recipe: ReleaseRecipe?
        let waitsFor: [String]
        let freedAt: Date?
        let others: [ReleaseRecord]
        let approvals: ReleaseApprovals?
        let now: Date

        let state: ReleaseWatch.State
        /// The tag is on GitHub at the planned commit.
        let tagged: ReleaseWatch.Tag?
        let failedChecks: [ReleaseNote]
        let checks: [ReleaseNote]
        /// Noted at another commit, so to be done again for this one.
        let staleChecks: [ReleaseNote]
        let missingBaselines: [ReleaseNote]

        init(
            _ record: ReleaseRecord, recipe: ReleaseRecipe?, waitsFor: [String], freedAt: Date?, others: [ReleaseRecord],
            approvals: ReleaseApprovals?, now: Date
        ) {
            self.record = record
            self.recipe = recipe
            self.waitsFor = waitsFor
            self.freedAt = freedAt
            // Another series is another thing.
            self.others = approvals == nil ? others : others.filter { $0.isInSeries(with: record) }
            self.approvals = approvals
            self.now = now
            state = record.watch?.state ?? .planned
            tagged = record.watch?.tag.flatMap { $0.commit == record.commit ? $0 : nil }
            checks = record.currentChecks
            staleChecks = record.staleChecks
            failedChecks = record.failedChecks
            missingBaselines = record.missingBaselines
        }

        // MARK: Plan and tag

        /// Nothing stands between the plan and its tag. A plan without one
        /// check isn't ready: nobody looked at it yet. Nor is one whose checks
        /// were noted at another commit: one of them may have failed there.
        var clear: Bool {
            record.openQuestions.isEmpty && record.openHolds.isEmpty && waitsFor.isEmpty
                && failedChecks.isEmpty && missingBaselines.isEmpty && staleChecks.isEmpty && !checks.isEmpty
                && record.stopped == nil && approvals?.tagLocks.isEmpty != false
        }

        /// The releases of its repo or lane that go first (crow#2019).
        var lane: [ReleaseLane.Lock] { approvals?.lane ?? [] }

        /// What the operator chose about how it went.
        var choice: ReleaseChoice.Kind? { record.choice(at: now) }
        var stage: ReleaseStage { record.stage(at: now) }
        /// GitHub or the session is doing what the operator approved.
        var isUnderWay: Bool { record.isRerunning(at: now) || record.openRollback != nil }

        /// It is clear, and nobody tagged it.
        var ready: Bool { state == .planned && clear && approvals?.push == nil }

        /// When the last thing the plan needed was in.
        var plannedAt: Date {
            let cleared = record.holds.compactMap(\.cleared?.at) + record.questions.compactMap(\.cleared?.at)
            let noted = (record.notes ?? []).filter { $0.kind != .check || $0.commit == record.commit }.map(\.at)
            let last = (cleared + noted + [freedAt, approvals?.recipeApproval?.at].compactMap { $0 }).reduce(record.plannedAt, max)
            return tagged.map { min(last, $0.seenAt) } ?? last
        }

        var plan: Step {
            func step(_ mark: Mark, _ text: String, at: Date? = nil) -> Step {
                Step(key: "plan", label: "Plan", mark: mark, text: text, at: at)
            }
            if tagged != nil || clear { return step(.done, count(record.changes.count, "change"), at: plannedAt) }
            if record.stopped != nil { return step(.held, "stopped") }
            let questions = record.openQuestions.count
            if questions > 0 { return step(.waits, count(questions, "open question")) }
            if !record.openHolds.isEmpty { return step(.held, "on hold") }
            if !failedChecks.isEmpty { return step(.problem, count(failedChecks.count, "failed check")) }
            if !waitsFor.isEmpty { return step(.held, "behind \(waitsFor[0])") }
            if !missingBaselines.isEmpty { return step(.now, "\(count(missingBaselines.count, "baseline")) to take") }
            if !staleChecks.isEmpty { return step(.now, "\(count(staleChecks.count, "check")) to repeat") }
            if checks.isEmpty { return step(.now, "no checks yet") }
            if approvals?.recipeApproval != nil {
                if let first = lane.first { return step(.held, "behind \(first.id)") }
                if record.noTag?.lock(at: now) != nil { return step(.held, "not at this hour") }
            }
            return recipe == nil ? step(.now, "no recipe yet") : step(.waits, "recipe to approve")
        }

        var tag: Step {
            func step(_ mark: Mark, _ text: String, at: Date? = nil) -> Step {
                Step(key: "tag", label: "Tag", mark: mark, text: text, at: at)
            }
            if let tagged { return step(.done, "pushed", at: tagged.seenAt) }
            if state == .taggedElsewhere { return step(.problem, "at another commit", at: record.watch?.tag?.seenAt) }
            if stage == .tagGone { return step(.problem, "gone from GitHub", at: record.tagAction?.finishedAt) }
            switch approvals?.push?.state {
            case .counting?: return step(.now, "in a few seconds")
            case .pushing?: return step(.now, "being pushed")
            case .pushed?: return step(.done, "pushed", at: record.tagAction?.finishedAt)
            case nil: break
            }
            return ready ? step(.waits, "your go") : step(.later, "not yet")
        }

        // MARK: Deploy

        var publishes: Bool {
            switch state {
            case .published, .publishedWithFailedCheck, .publishFailed: true
            default: recipe?.publish != nil
            }
        }

        var deploy: Step {
            func step(_ mark: Mark, _ text: String, at: Date? = nil) -> Step {
                Step(key: "deploy", label: publishes ? "Publish" : "Deploy", mark: mark, text: text, at: at)
            }
            if stage == .unread { return step(.unknown, "can't tell yet") }
            guard tagged != nil else { return step(.later, "not yet") }
            let since = record.watch?.since
            if record.isRerunning(at: now) { return step(.now, "running again") }
            if record.openRollback != nil { return step(.now, "being rolled back") }
            if stage == .rolledBack { return step(.held, "rolled back", at: record.rollbackAction?.finishedAt) }
            if stage == .halfRolledBack { return step(.problem, record.lastRollback == .failed ? "roll-back failed" : "roll-back not reported", at: record.rollbackAction?.finishedAt) }
            switch state {
            case .planned, .taggedElsewhere: return step(.later, "not yet")
            case .tagged: return step(.now, "waiting for it to start")
            case .running: return step(.now, "running")
            case .failedBeforeDeploy: return step(.problem, "never started", at: since)
            case .deployFailed, .publishFailed: return step(.problem, "failed", at: since)
            case .live: return step(.done, "live", at: record.live?.at ?? since)
            case .published: return step(.done, "published", at: record.live?.at ?? since)
            case .liveWithFailedCheck: return step(.flawed, "live, a check failed", at: record.live?.at ?? since)
            case .publishedWithFailedCheck:
                return step(.flawed, "published, a check failed", at: record.live?.at ?? since)
            case .nothingToDeploy: return step(.done, "nothing to deploy", at: since)
            case .cantTell: return step(.unknown, deployedUnseen ? "the job passed" : "can't tell yet")
            }
        }

        /// The deploy job passed, and the recipe can't say what is live. Crow
        /// stops there, and the session's agent goes on.
        var deployedUnseen: Bool { state == .cantTell && record.watch?.reason == .noLiveCheck }

        /// It is out: there is something to test.
        var shipped: Bool {
            guard tagged != nil else { return false }
            switch state {
            case .live, .liveWithFailedCheck, .published, .publishedWithFailedCheck, .nothingToDeploy: return true
            default: return false
            }
        }

        // MARK: Test

        var openTests: Int { record.openTests.count }
        var failedTests: Int { record.tests.count { $0.result == "failed" } }
        var failedLater: Int { (record.later ?? []).count { $0.result == .failed } }

        var test: Step {
            func step(_ mark: Mark, _ text: String, at: Date? = nil) -> Step {
                Step(key: "test", label: "Test", mark: mark, text: text, at: at)
            }
            // A result that was noted shows, whatever Crow knows of the deploy.
            guard shipped || deployedUnseen || record.tests.contains(where: { $0.result != nil }) else {
                return step(.later, "not yet")
            }
            let all = record.tests.count { $0.movedTo == nil }
            if let moved = record.tests.first(where: { $0.movedTo != nil })?.movedTo, openTests == 0 {
                return step(.held, "\(count(record.tests.count - all, "test")) moved to \(moved.split(separator: "@").last ?? "")")
            }
            if let closed = record.closed, closed.tested != true { return step(.held, "closed without it", at: closed.at) }
            let waiting = record.openLater.count
            guard all > 0 || waiting > 0 || failedLater > 0 else { return step(.later, "none listed") }
            let failed = failedTests > 0 ? "\(failedTests) of \(all) failed"
                : failedLater > 0 ? "\(count(failedLater, "later check")) failed" : nil
            if openTests > 0 {
                return step(failed == nil ? .now : .problem, (failed.map { $0 + ", " } ?? "") + "\(openTests) of \(all) to go")
            }
            let at = record.tests.compactMap(\.at).max()
            if let failed { return step(.problem, failed, at: at) }
            if waiting > 0 { return step(.now, "\(count(waiting, "later check")) to go") }
            let skipped = record.tests.count { $0.result == "skipped" }
            return step(.done, "\(all - skipped) passed" + (skipped > 0 ? ", \(skipped) skipped" : ""), at: at)
        }

        // MARK: Words

        var headline: String {
            if record.isClosed, tagged == nil { return closed }
            if stage == .unread, !record.isClosed { return "GitHub can't be read. Crow can't tell how it goes on" }
            guard tagged != nil else {
                if state == .taggedElsewhere { return "\(record.version) was tagged at another commit" }
                if record.stopped != nil { return "Stopped" }
                if stage == .tagGone { return "The tag isn't on GitHub any more" }
                switch approvals?.push?.state {
                case .counting?: return "Approved. Tagging in a few seconds"
                case .pushing?: return "Pushing the tag"
                case .pushed?: return "Tagged. Nothing has started yet"
                case nil: break
                }
                if ready { return "Ready to tag" }
                if !record.openQuestions.isEmpty { return "Waiting for an answer" }
                if !record.openHolds.isEmpty { return "On hold" }
                if !failedChecks.isEmpty { return "A check failed" }
                if !waitsFor.isEmpty { return "Waiting for another release" }
                if approvals?.recipeApproval != nil, checks.isEmpty == false, missingBaselines.isEmpty, staleChecks.isEmpty {
                    if let first = lane.first { return "Waiting for \(first.id)" }
                    if record.noTag?.lock(at: now) != nil { return "Not to be tagged at this hour" }
                }
                if approvals?.asks != nil { return "Waiting for your approval" }
                return "Being planned"
            }
            // Closed or replaced, it can still be run again on GitHub.
            if stage == .deploying, !isUnderWay, record.closed != nil || record.replaced != nil { return outcome }
            if record.isClosed { return closed }
            if record.isRerunning(at: now) { return "Running the failed jobs again" }
            if record.openRollback != nil { return "Being rolled back" }
            if stage == .rolledBack { return "Rolled back" }
            if let replaced = record.replaced {
                let by = "eplaced by \(replaced.by.split(separator: "@").last ?? "a later version")"
                return stage == .failed || stage == .halfRolledBack ? "\(outcome). R\(by)" : "R\(by)"
            }
            if record.openCancel != nil, state == .running || record.watch?.reason == .runOverdue { return "Cancelling the run" }
            switch choice {
            case .nextVersion: return "\(outcome). To be fixed in the next version"
            case .rollback where record.rollback == nil: return "\(outcome). The session writes the roll-back"
            case .look: return "\(outcome). Being looked into"
            default: return outcome
            }
        }

        private var rollbackTrouble: String {
            record.lastRollback == .failed ? "The roll-back failed" : "The roll-back wasn't reported"
        }

        private var closed: String {
            let left = record.leftObjects.count
            return (record.closed?.tested == true ? "\(outcome). Closed" : "Closed without testing") + (left > 0 ? ". \(count(left, "test object")) to clean up" : "")
        }

        /// How it went, whatever was chosen since.
        private var outcome: String {
            if stage == .halfRolledBack { return rollbackTrouble }
            switch state {
            case .planned, .taggedElsewhere, .tagged: return "Tagged. Nothing has started yet"
            case .running: return publishes ? "Publishing" : "Deploying"
            case .failedBeforeDeploy:
                let cancel = record.lastAction(ReleaseAction.cancelRun)
                let isCancelled = cancel?.outcome == ReleaseAction.CancelOutcome.stopped.rawValue && cancel?.attempt == record.run?.attempt
                return (isCancelled ? "Cancelled" : "It failed") + " before the deploy. Production is unchanged"
            case .deployFailed: return "The deploy failed"
            case .publishFailed:
                let cancel = record.lastAction(ReleaseAction.cancelRun)
                let isCancelled = cancel?.outcome == ReleaseAction.CancelOutcome.partway.rawValue && cancel?.attempt == record.run?.attempt
                return isCancelled ? "Publishing was cancelled partway" : "Publishing failed"
            case .live, .published, .nothingToDeploy:
                let out = state == .live ? "Live" : state == .published ? "Published" : "Tagged, with nothing to deploy"
                return withTests(out, tested: "\(out) and tested")
            case .liveWithFailedCheck: return withTests("Live, with a failed check")
            case .publishedWithFailedCheck: return withTests("Published, with a failed check")
            case .cantTell:
                return withTests(deployedUnseen ? "Deployed. Crow can't tell what is live" : "Crow can't tell yet how it went")
            }
        }

        /// `out`, with how the tests went once that is known.
        private func withTests(_ out: String, tested: String? = nil) -> String {
            if failedTests > 0 { return "\(out). \(count(failedTests, "test")) failed" }
            if failedLater > 0 { return "\(out). \(count(failedLater, "later check")) failed" }
            return record.tests.contains { $0.result != nil } && openTests == 0 && record.openLater.isEmpty
                ? tested ?? "\(out). The tests are done" : out
        }

        /// A later version of the repo that was seen live.
        var replacedBy: ReleaseRecord? {
            guard let live = record.live else { return nil }
            return others.filter { $0.live.map { $0.at > live.at } == true }.max { $0.live!.at < $1.live!.at }
        }

        var production: String? {
            if stage == .unread, !publishes { return "Not known" }
            guard tagged != nil, !publishes, state != .nothingToDeploy else { return nil }
            if record.openRollback != nil { return "The session is rolling it back" }
            if stage == .rolledBack {
                return "Rolled back" + (record.rollbackAction?.detail.map { ": \($0)" } ?? "")
            }
            // Some of its commands may have run.
            if record.isHalfRolledBack {
                return "Not known. \(rollbackTrouble)" + (record.rollbackAction?.detail.map { ": \($0)" } ?? "")
            }
            switch state {
            case .planned, .taggedElsewhere: return nil
            case .tagged: return "Unchanged so far"
            case .running:
                return record.run?.deployStatus == "in_progress" ? "The deploy job is changing it now" : "Unchanged so far"
            case .failedBeforeDeploy: return "Unchanged"
            case .live, .liveWithFailedCheck:
                return replacedBy.map { "\($0.version) has replaced \(record.version)" } ?? "Serves \(record.version)"
            case .deployFailed, .publishFailed, .published, .publishedWithFailedCheck, .nothingToDeploy, .cantTell:
                return record.watch?.serving ?? "Not known" + (before.map { ". \($0.version) was live before" } ?? "")
            }
        }

        /// The version that was live when a deploy failed (crow#2019).
        private var before: ReleaseRecord? {
            guard approvals != nil, state == .deployFailed, let since = record.watch?.since else { return nil }
            return others.filter { $0.live.map { $0.at < since } == true && $0.lastRollback != .done }
                .max { $0.live!.at < $1.live!.at }
        }

        // MARK: Waiting on the operator

        /// Someone went on after what happened here: a later version was
        /// planned, tagged or seen live since. One that was planned already
        /// says nothing about it.
        var answered: Bool {
            if choice == .nextVersion || choice == .rollback { return true }
            // On the card the operator says how to go on. A plan says nothing
            // about the release that failed.
            if approvals != nil, state != .taggedElsewhere { return overtaken }
            let since = record.watch?.since ?? record.plannedAt
            return others.contains { other in
                guard other.createdAt > record.createdAt else { return false }
                let tag = other.watch?.tag.flatMap { $0.commit == other.commit ? $0.seenAt : nil }
                return [other.createdAt, tag, other.live?.at].contains { $0.map { $0 > since } == true }
            }
        }
        /// A later version was tagged. With approvals on it is the rule the lane
        /// goes by, so a release that holds it isn't taken for finished.
        var overtaken: Bool {
            approvals?.isOvertaken ?? others.contains { $0.createdAt > record.createdAt && $0.watch?.tag?.commit == $0.commit }
        }

        var waits: Waits? {
            if let waits = decision { return waits }
            guard approvals != nil else { return nil }
            // A later check asks for as long as it isn't settled, whatever came
            // after the release (crow#2021).
            let needs = record.laterNeeds(at: now), asked = self.asked
            guard let since = (needs.map(\.since) + [asked?.since].compactMap { $0 }).min() else { return nil }
            return Waits(text: (needs.map(\.text) + [asked?.text].compactMap { $0 }).joined(separator: "\n"), since: since)
        }

        /// The approvals the release waits for. One that Crow closed can still
        /// have a finding to file.
        private var asked: Waits? {
            guard let approvals, let asks = approvals.asks, !overtaken, !record.isClosed || record.closed?.tested == true else { return nil }
            if ready, approvals.waiting.map(\.kind) == [.tag] { return Waits(text: asks, since: plannedAt) }
            return Waits(text: asks, since: approvals.waiting.map(\.since).min() ?? record.plannedAt)
        }

        /// Its tag or its deploy goes on, or may, and other releases wait for it,
        /// whatever came after.
        var holdsOn: Bool { approvals != nil && [.tagging, .deploying].contains(stage) }

        /// What waits on the operator besides an approval.
        private var decision: Waits? {
            let since = record.watch?.since ?? record.plannedAt
            if stage == .unread {
                // GitHub comes back by itself, as a rule.
                guard approvals != nil, !record.isClosed, record.isLongUnread(at: now), let from = record.unreadSince else { return nil }
                return Waits(
                    text: ReleaseCard.unreadable, since: from.addingTimeInterval(ReleaseRecovery.unreachableFor))
            }
            guard tagged != nil || state == .taggedElsewhere else {
                guard !overtaken, record.stopped == nil else { return nil }
                if stage == .tagGone, approvals != nil {
                    return Waits(
                        text: "The tag that was pushed isn't on GitHub any more. See that nothing deploys, then stop the release",
                        since: record.tagAction?.finishedAt ?? since)
                }
                if let quiet = approvals?.quietSince {
                    return Waits(
                        text: "Nothing has happened for 7 days. Stop it, or keep it",
                        since: quiet.addingTimeInterval(ReleaseRecovery.quietFor))
                }
                if let first = record.openQuestions.map(\.at).min() {
                    return Waits(
                        text: record.openQuestions.count == 1
                            ? "Answer: \(record.openQuestions[0].question)"
                            : "Answer \(record.openQuestions.count) questions", since: first)
                }
                return ready && approvals == nil ? Waits(text: "Ready to tag. Tag it, or say what holds it", since: plannedAt) : nil
            }
            guard !isUnderWay, stage != .rolledBack, holdsOn || (!record.isClosed && record.replaced == nil) else { return nil }
            if stage == .halfRolledBack {
                guard !answered else { return nil }
                return Waits(text: "\(headline). Decide how to go on", since: record.rollbackAction?.finishedAt ?? since)
            }
            switch state {
            case .taggedElsewhere:
                guard !answered else { return nil }
                return Waits(text: "The tag is at another commit than the plan. Plan the next version, or look into it", since: since)
            case .failedBeforeDeploy, .deployFailed, .publishFailed:
                guard !answered else { return nil }
                return Waits(text: "\(headline). Decide how to go on", since: since)
            case .liveWithFailedCheck, .publishedWithFailedCheck:
                // A test that ran means someone went on.
                guard !overtaken, choice == nil, !record.tests.contains(where: { $0.result != nil }) else { return nil }
                return Waits(text: "\(headline). Look into it, or go on to test", since: since)
            case .cantTell:
                guard holdsOn || !overtaken, choice != .wait else { return nil }
                switch record.watch?.reason {
                case .noRecipe where approvals != nil, .noDeployJob where approvals != nil, .deploySkipped where approvals != nil:
                    // Crow has stopped looking, and the next release waits.
                    return Waits(text: "Crow can't tell how it went. Look at the run, then close it or wait", since: since)
                case .githubUnreachable where approvals != nil && stage == .unclear:
                    return Waits(text: ReleaseCard.unreadable, since: since)
                case .urlNotAllowed:
                    return Waits(text: "Allow the version URL in Settings → Integrations → Releases", since: since)
                case .notPublished: return Waits(text: "The GitHub release isn't complete. Look at it", since: since)
                case .runNotStarted: return Waits(text: "The run hasn't started. Look at it on GitHub", since: since)
                case .runOverdue: return Waits(text: "The run takes far longer than usual. Look at it", since: since)
                case .notSeenLive where now.timeIntervalSince(since) >= ReleaseCard.slowToShow:
                    return Waits(text: "The deploy passed, and production doesn't show \(record.version). Look at it", since: since)
                // GitHub comes back by itself, and the session's agent looks
                // into the rest.
                case .notSeenLive, .githubUnreachable, .noRecipe, .noDeployJob, .deploySkipped, .noLiveCheck, nil:
                    return nil
                }
            case .planned, .tagged, .running, .live, .published, .nothingToDeploy: return nil
            }
        }

        var finished: Bool {
            if waits != nil { return false }
            // Whatever came after: what a test left in production is still there.
            if !record.leftObjects.isEmpty { return false }
            if isUnderWay || holdsOn { return false }
            if stage == .deploying, record.closed != nil || record.replaced != nil { return false }
            if record.isClosed || record.replaced != nil || stage == .rolledBack { return true }
            if stage == .unread || choice == .rollback { return false }
            if stage == .halfRolledBack { return true } // answered
            switch state {
            case .planned: return overtaken || record.stopped != nil
            case .taggedElsewhere, .failedBeforeDeploy, .deployFailed, .publishFailed: return true // answered
            // Its deploy still goes on, whatever came after.
            case .tagged, .running: return false
            case .cantTell: return overtaken || (deployedUnseen && !record.tests.isEmpty && openTests == 0 && record.openLater.isEmpty)
            case .live, .liveWithFailedCheck, .published, .publishedWithFailedCheck, .nothingToDeploy:
                return overtaken || (openTests == 0 && record.openLater.isEmpty)
            }
        }

        private func count(_ number: Int, _ what: String) -> String { "\(number) \(what)\(number == 1 ? "" : "s")" }
    }
}

extension ReleaseCard {
    /// `waits_on_you`, the same wherever it is sent.
    var waitsJSON: JSONValue {
        waits.map {
            .object(["text": .string($0.text), "since": .string(SharedISO8601.plain.string(from: $0.since))])
        } ?? .null
    }

    /// `card` on the wire. `look` says how old what it knows of GitHub is.
    func json(look: JSONValue) -> JSONValue {
        func date(_ date: Date?) -> JSONValue { date.map { .string(SharedISO8601.plain.string(from: $0)) } ?? .null }
        var card: [String: JSONValue] = [
            "headline": .string(headline),
            "steps": .array(steps.map { step in
                .object([
                    "key": .string(step.key), "label": .string(step.label), "state": .string(step.mark.rawValue),
                    "text": .string(step.text), "at": date(step.at),
                ])
            }),
            "production": production.map(JSONValue.string) ?? .null,
            "waits_on_you": waitsJSON,
            "finished": .bool(finished),
            "look": look,
            "later": later,
        ]
        if let approvals { card["approvals"] = approvals.json }
        return .object(card)
    }
}
