import CrowCore
import CrowIPC
import Foundation

/// What the operator can approve on a release's card now, what locks the tag,
/// where a tag that was approved stands (crow#2018, ADR 0046), and what the
/// operator can choose when it failed or can't be told (crow#2019).
///
/// Worked out here from the record and the recipe, so the card, the check of an
/// approval that comes in and the last check before the push can't disagree.
/// Pure: it approves and pushes nothing. It is made only while the trial flag
/// `release.approvals` is on.
struct ReleaseApprovals: Equatable {
    typealias Kind = ReleaseApproval.Kind

    /// The operator can cancel for this long after approving a tag.
    static let countdown: TimeInterval = 10

    struct Offer: Equatable {
        /// The id its approval gets. A page that shows an older state sends an
        /// id that was used, and gets what became of it.
        var id: String
        var kind: Kind
        var title: String
        /// Why it can't be approved now. Empty: it can.
        var locks: [String]
        /// What to know before approving. None of it locks.
        var warnings: [String]
        var shown: ReleaseShown
        var since: Date
        /// The release waits for it. One that it no longer needs stays on
        /// offer, and nobody is asked for it.
        var isNeeded: Bool
    }

    /// A tag that was approved and isn't settled yet, or was just pushed.
    struct Push: Equatable {
        enum State: String { case counting, pushing, pushed }
        var state: State
        var approval: ReleaseApproval
        /// Until the push starts, in whole seconds.
        var secondsLeft: Int
    }

    /// What the operator can say about a failure, or about what Crow can't tell.
    /// It is no approval: it changes nothing in production.
    struct Choice: Equatable {
        var id: String
        var kind: ReleaseChoice.Kind
        var title: String
    }

    let offers: [Offer]
    let choices: [Choice]
    /// Where to look at the run, while Crow can't tell how it goes.
    let runURL: String?
    let push: Push?
    /// How the last try to tag ended, when it isn't plain from the rest.
    let note: String?
    /// How the last run again, cancel or roll-back went.
    let report: String?
    /// Why the tag can't be approved. Also while there is no offer to tag.
    let tagLocks: [String]
    let stage: ReleaseStage
    /// The releases that go first (crow#2019).
    let lane: [ReleaseLane.Lock]
    /// A later version took over, so nobody is asked about this one.
    let isOvertaken: Bool
    /// Since when nothing happened to a plan, once that is a week.
    let quietSince: Date?
    /// When the recipe in force was approved; nil while it is a draft.
    let recipeApproval: ReleaseRecipeHistory.Approval?
    /// The release can be stopped, or the stop undone.
    let canStop: Bool
    /// The release can be closed without testing it.
    let canClose: Bool
    /// Why it can't be closed, when it was tagged and may still deploy.
    let closeLock: String?

    private let record: ReleaseRecord
    private let recipe: ReleaseRecipeHistory?
    private let now: Date

    /// - Parameters:
    ///   - waitsFor: why each release it waits for still counts.
    ///   - sharing: the other repos in the recipe's lane.
    ///   - lane: the releases that have to finish first.
    ///   - others: the repo's other releases.
    init(
        _ record: ReleaseRecord, recipe: ReleaseRecipeHistory?, waitsFor: [String], sharing: [String],
        lane: [ReleaseLane.Lock] = [], others: [ReleaseRecord], now: Date
    ) {
        self.record = record
        self.recipe = recipe
        self.now = now
        let current = recipe?.current
        recipeApproval = current?.approved
        self.lane = lane
        tagLocks = Self.locks(record, recipe: current, waitsFor: waitsFor) + lane.map(\.words)
            + [record.noTag?.lock(at: now)].compactMap { $0 }
        quietSince = record.quietSince(at: now)
        report = Self.report(record)

        let stage = record.stage(at: now)
        self.stage = stage
        let seen = record.watch?.tag
        let tagged = seen?.commit == record.commit
        let settled = record.tagAction?.outcome.flatMap(ReleaseAction.TagOutcome.init)
        if tagged {
            push = nil
        } else if let action = record.tagAction, action.outcome == nil || settled == .pushed,
                  let approval = record.approvals.first(where: { $0.id == action.approval }) {
            push = Push(state: settled == .pushed ? .pushed : .pushing, approval: approval, secondsLeft: 0)
        } else if let approval = record.countingTag {
            let left = approval.at.addingTimeInterval(Self.countdown).timeIntervalSince(now)
            push = Push(state: .counting, approval: approval, secondsLeft: Int(min(max(0, left), Self.countdown).rounded(.up)))
        } else {
            push = nil
        }

        let onGitHub = seen != nil || [.pushed, .outside, .elsewhere].contains(settled)
        // A tag that is gone starts nothing any more, so stopping ends it.
        canStop = (!onGitHub || stage == .tagGone) && push?.state != .pushing
        note = Self.note(record, tagged: tagged)

        let choice = record.choice(at: now)
        let later = others.first(where: record.isOvertaken(by:))
        isOvertaken = later != nil || record.replaced != nil
        let isUnderWay = record.isRerunning(at: now) || record.openRollback != nil
        choices = Self.choices(record, stage: stage, current: choice, isUnderWay: isUnderWay, overtaken: isOvertaken, quiet: quietSince != nil)
        runURL = stage == .unread || (tagged && record.watch?.state == .cantTell)
            ? record.run?.url ?? "https://github.com/\(record.repo)/actions" : nil
        let isOver = record.isClosed || record.replaced != nil
        let longUnread = record.isLongUnread(at: now)
        closeLock = isOver ? nil
            : stage == .unread ? (longUnread ? nil : "It can't be closed while it may be deploying, and GitHub can't be read")
            : tagged && stage == .deploying ? "It can't be closed during a deploy" : nil
        canClose = !isOver && longUnread || tagged && !isOver
            && ([.unclear, .rolledBack, .halfRolledBack].contains(stage)
                || (stage == .out && (!record.openTests.isEmpty || !record.openLater.isEmpty || record.watch?.reason == .noLiveCheck)))

        guard record.stopped == nil, tagged || seen == nil else {
            offers = []
            return
        }
        // Nobody is asked for what a release that isn't out, or is over, needs.
        let isTestable = !isOver && ![.failed, .unclear, .rolledBack, .halfRolledBack, .tagGone, .unread].contains(stage) && !isUnderWay
        var offers: [Offer] = []
        func offer(
            _ kind: Kind, id: String? = nil, _ title: String, items: [String], locks: [String] = [], warnings: [String] = [],
            since: Date, isNeeded: Bool = true
        ) {
            offers.append(Offer(
                id: id ?? "\(kind.rawValue)-\(record.approvals.count { $0.kind == kind.rawValue } + 1)", kind: kind,
                title: title, locks: locks, warnings: warnings,
                shown: Self.shown(record, recipeVersion: current?.version, items: items), since: since, isNeeded: isNeeded))
        }

        if let current, current.isDraft {
            offer(
                .recipe, id: "recipe-\(current.version)", "How \(record.repo) releases (version \(current.version))",
                items: current.recipe.words, since: max(current.savedAt, record.plannedAt),
                // It is for the tag. The next plan asks for it again.
                isNeeded: !tagged && stage != .tagGone && stage != .unread)
        }
        if tagged, !isOver, !isOvertaken {
            for found in Self.recovery(record, stage: stage, choice: choice, lane: lane, publishes: current?.recipe.deploy == nil, now: now) {
                offer(
                    found.kind, found.title, items: found.items, locks: found.locks, since: found.since,
                    isNeeded: found.isNeeded)
            }
        }
        let reads = (record.reads ?? []).filter { record.approval(.reads, covering: $0.check) == nil }
        let quiet = record.tests.filter { $0.isOpen && $0.onlyReads && record.approval(.reads, covering: $0.words) == nil }
        if !reads.isEmpty || !quiet.isEmpty {
            // Once it is out, what the plan listed is no longer waited for:
            // only a test that hasn't run, or a check the session asked for since.
            let out = tagged ? record.outcomeAt : nil
            let wanted = reads.filter { read in out.map { !read.fromRecipe && read.at > $0 } ?? true }
            offer(
                .reads, "The checks that only read", items: reads.map(\.check) + quiet.map(\.words),
                since: wanted.map(\.at).min() ?? record.live?.at ?? record.plannedAt,
                isNeeded: isTestable && (!wanted.isEmpty || !quiet.isEmpty))
        }
        if !onGitHub, push == nil {
            var warnings: [String] = []
            if let lane = current?.recipe.lane, !sharing.isEmpty {
                warnings.append(
                    "\(sharing.joined(separator: ", ")) deploys to \(lane) too. Crow waits for the releases planned here, "
                        + "and can't see one that was tagged without a plan")
            }
            if let later {
                warnings.append("\(later.version) was planned after this release and is tagged already")
            }
            offer(
                .tag, "Tag and deploy", items: Self.tagItems(record, current?.recipe), locks: tagLocks, warnings: warnings,
                since: record.plannedAt)
        }
        let tests = record.tests.filter { $0.isOpen && !$0.onlyReads && record.approval(.tests, covering: $0.words) == nil }
        if !tests.isEmpty {
            offer(
                .tests, "The tests that change something", items: tests.map(\.words),
                since: record.live?.at ?? record.plannedAt, isNeeded: isTestable)
        }
        let findings = (record.findings ?? []).filter { $0.filedAt == nil && record.approval(.filing, covering: $0.words) == nil }
        if !findings.isEmpty {
            offer(
                .filing, "Filing what the tests found", items: findings.map(\.words),
                since: findings.map(\.at).min() ?? record.plannedAt)
        }
        self.offers = offers
    }

    /// Those the operator can press now.
    var open: [Offer] { offers.filter { $0.locks.isEmpty } }

    /// Those it waits on the operator for.
    var waiting: [Offer] { open.filter(\.isNeeded) }

    /// What waits on the operator, in words; nil when nothing does.
    var asks: String? {
        guard !waiting.isEmpty else { return nil }
        if waiting.map(\.kind) == [.tag] { return "Ready to tag. Tag it, or say what holds it" }
        let names = waiting.map { offer in
            let count = offer.shown.items.count
            return switch offer.kind {
            case .recipe: "the recipe"
            case .reads: Self.count(count, "check")
            case .tag: "the tag"
            case .tests: Self.count(count, "test")
            case .filing: "filing \(Self.count(count, "finding"))"
            case .rerun: "running the failed jobs again"
            case .cancelRun: "cancelling the run"
            case .rollback: "the roll-back"
            }
        }
        return "Approve " + (names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names.last!)
    }

    // MARK: - Working it out

    /// What stands between the plan and its tag. A change nobody decided about
    /// is none of it.
    private static func locks(
        _ record: ReleaseRecord, recipe: ReleaseRecipeHistory.Version?, waitsFor: [String]
    ) -> [String] {
        func about(_ change: String?) -> String { change.map { " (\($0))" } ?? "" }
        var locks: [String] = []
        if let stopped = record.stopped { locks.append("Stopped by \(stopped.by)") }
        if let recipe {
            if recipe.isDraft { locks.append("The recipe isn't approved") }
        } else {
            locks.append("\(record.repo) has no recipe that Crow can read")
        }
        locks += record.openHolds.map { "On hold\(about($0.change)): \($0.reason)" }
        locks += record.openQuestions.map { "Not answered\(about($0.change)): \($0.question)" }
        locks += waitsFor.map { "Waits: \($0)" }
        locks += record.failedChecks.map { "A check failed: \($0.name)" }
        locks += record.staleChecks.map { "To check again at this commit: \($0.name)" }
        if record.currentChecks.isEmpty, record.staleChecks.isEmpty { locks.append("No checks yet") }
        locks += record.missingBaselines.map { "A baseline to take: \($0.name)" }
        return locks
    }

    static func shown(_ record: ReleaseRecord, recipeVersion: Int?, items: [String]) -> ReleaseShown {
        func note(_ note: ReleaseNote) -> String { note.note.map { " (\($0))" } ?? "" }
        let notes = record.notes ?? []
        return ReleaseShown(
            commit: record.commit, changes: record.changes.map { "\($0.id) \($0.title)" },
            risks: notes.filter { $0.kind == .risk }.map { "\($0.name)\(note($0))" },
            checks: notes.filter { $0.kind != .risk }.map { found in
                let stale = found.kind == .check && found.commit != record.commit ? " at \(found.commit.prefix(7))" : ""
                return "\(found.name): \(found.result ?? "")\(stale)\(note(found))"
            },
            recipeVersion: recipeVersion, items: items)
    }

    private static func tagItems(_ record: ReleaseRecord, _ recipe: ReleaseRecipe?) -> [String] {
        ["Push the tag \(record.version) to \(record.repo), at \(record.commit)"] + (recipe?.startWords ?? [])
    }

    /// What the push would be approved for now: with ``tagLocks``, what the
    /// last check before it compares.
    var tagShown: ReleaseShown {
        Self.shown(record, recipeVersion: recipe?.current?.version, items: Self.tagItems(record, recipe?.current?.recipe))
    }

    private static func note(_ record: ReleaseRecord, tagged: Bool) -> String? {
        let pushed = record.actions.contains { $0.kind == ReleaseAction.tag && $0.outcome == ReleaseAction.TagOutcome.pushed.rawValue }
        if tagged { return pushed || record.isPushing ? nil : "Tagged outside this card" }
        guard let last = record.approvals.last(where: { $0.kind == Kind.tag.rawValue }) else { return nil }
        if let action = record.actions.last(where: { $0.approval == last.id }) {
            return switch action.outcome.flatMap(ReleaseAction.TagOutcome.init) {
            case .outside: "Tagged outside this card"
            case .notPushed: "Nothing was tagged. \(action.detail ?? "The push failed")"
            case .elsewhere: action.detail
            case .pushed, nil: nil
            }
        }
        return last.ended.map { "Nothing was tagged. \($0.why)" }
    }

    static func count(_ number: Int, _ what: String) -> String { "\(number) \(what)\(number == 1 ? "" : "s")" }
}

// MARK: - The record

extension ReleaseRecord {
    var currentChecks: [ReleaseNote] { (notes ?? []).filter { $0.kind == .check && $0.commit == commit } }
    /// Noted at another commit, so to be done again for this one.
    var staleChecks: [ReleaseNote] { (notes ?? []).filter { $0.kind == .check && $0.commit != commit } }
    var failedChecks: [ReleaseNote] { currentChecks.filter { $0.result == "failed" } }
    var missingBaselines: [ReleaseNote] { (notes ?? []).filter { $0.kind == .baseline && $0.result == "missing" } }

    /// The approval of this commit that names `item`, word for word, and
    /// wasn't used for it yet.
    func approval(_ kind: ReleaseApproval.Kind, covering item: String) -> ReleaseApproval? {
        approvals.last {
            $0.kind == kind.rawValue && $0.ended == nil && $0.commit == commit && $0.items.contains(item)
                && $0.used?.contains(item) != true
        }
    }

    /// `item` ran, or was filed, under `approval`. A test that changes
    /// something needs another to run again, and a finding to be filed again. A
    /// check that only reads may run as often as it takes.
    mutating func use(_ approval: ReleaseApproval?, for item: String) {
        guard let approval, approval.kind != ReleaseApproval.Kind.reads.rawValue,
              let index = approvals.firstIndex(where: { $0.id == approval.id })
        else { return }
        approvals[index].used = (approvals[index].used ?? []) + [item]
    }

    /// When it was known how the release went: it is out, or it failed. Nil
    /// while that isn't settled.
    var outcomeAt: Date? {
        guard let watch else { return nil }
        switch watch.state {
        case .live, .liveWithFailedCheck, .published, .publishedWithFailedCheck, .nothingToDeploy: return live?.at ?? watch.since
        case .failedBeforeDeploy, .deployFailed, .publishFailed: return watch.since
        case .cantTell: return watch.reason == .noLiveCheck ? watch.since : nil
        case .planned, .taggedElsewhere, .tagged, .running: return nil
        }
    }

    /// The last push of its tag.
    var tagAction: ReleaseAction? { actions.last { $0.kind == ReleaseAction.tag } }
    /// A push started, and how it ended isn't known.
    var isPushing: Bool { tagAction.map { $0.outcome == nil } ?? false }

    /// The approval to tag that counts down now: not ended, and not used.
    var countingTag: ReleaseApproval? {
        approvals.last { approval in
            approval.kind == ReleaseApproval.Kind.tag.rawValue && approval.ended == nil
                && !actions.contains { $0.approval == approval.id }
        }
    }

    /// Ends the approvals `which` picks that still count.
    mutating func endApprovals(_ why: String, by: String?, at now: Date, where which: (ReleaseApproval) -> Bool) {
        for index in approvals.indices where approvals[index].ended == nil && which(approvals[index]) {
            approvals[index].ended = ReleaseEnded(at: now, by: by, why: why)
        }
    }

    /// A line for its session, or for whoever stands in for it.
    /// - Parameter must: someone has to act on it, also when its session is gone.
    mutating func tell(_ text: String, must: Bool = false, at now: Date) {
        messages = (messages ?? []) + [ReleaseMessage(
            text: "[crow] \(text)\nConfirm it with `crow release show --release \(id)` before you act on it.\n", at: now, must: must ? true : nil)]
    }
}

extension ReleaseTest {
    /// Someone said that it changes nothing. One nobody said that of doesn't
    /// pass as a read.
    var onlyReads: Bool { effects?.isEmpty == true }

    /// What the operator approves.
    var words: String {
        let kinds = effects.map { effects in
            effects.map { effect in
                switch effect {
                case .writes: "writes data"
                case .spends: "spends money"
                case .reachesPeople: "reaches people"
                }
            }.joined(separator: ", ")
        } ?? "nobody said what it changes"
        return title + (does.map { ": \($0)" } ?? "") + (kinds.isEmpty ? "" : " [\(kinds)]")
    }
}

extension ReleaseFinding {
    var words: String { title + (note.map { ": \($0)" } ?? "") }
}

extension ReleaseRecipe {
    /// What pushing a tag starts.
    var startWords: [String] {
        guard !tagStarts.isEmpty else { return ["The tag starts nothing"] }
        var words = tagStarts.map { "The tag starts \($0.workflow): \($0.does)" }
        if case .githubJob(let workflow, let job)? = deploy {
            words.append("The job '\(job)' of \(workflow) deploys it\(lane.map { " to \($0)" } ?? "")")
        }
        return words
    }

    /// All of it, for the operator to approve.
    var words: [String] {
        startWords
            + (deploy == nil ? lane.map { ["It shares the production system \($0) with every repo that names it"] } ?? [] : [])
            + zip(live + [publish].compactMap { $0 }, reads).map { check, read in
                "To tell what is \(deploy == nil && publish != nil ? "published" : "live"): \(read)\(check.answer)"
            }
            + (deploy != nil && live.isEmpty ? ["Crow can't tell what is live: the session's agent has to look"] : [])
            + knownRed.map { "'\($0.job)' of \($0.workflow) may be red: \($0.why)" }
    }
}

extension ReleaseCheck {
    /// What Crow looks for in the answer of a version URL.
    fileprivate var answer: String {
        guard case .versionURL(_, let field, let reports) = self else { return "" }
        let what = reports == .commit ? "the commit" : "the version"
        return field.map { ", where the field '\($0)' is \(what)" } ?? ", which has \(what) in its text"
    }
}

extension ReleaseShown {
    /// What changed from this to `now`, a line each. Empty when nothing did.
    func difference(to now: ReleaseShown) -> [String] {
        var lines: [String] = []
        if commit != now.commit { lines.append("The commit was \(commit.prefix(12)), and is now \(now.commit.prefix(12))") }
        if recipeVersion != now.recipeVersion {
            func name(_ version: Int?) -> String { version.map { "version \($0)" } ?? "none" }
            lines.append("The recipe was \(name(recipeVersion)), and is now \(name(now.recipeVersion))")
        }
        func compare(_ before: [String], _ after: [String], _ what: String, _ many: String) {
            guard before != after else { return }
            let added = after.filter { !before.contains($0) }, gone = before.filter { !after.contains($0) }
            lines += added.map { "New \(what): \($0)" } + gone.map { "No longer there: \(what) \($0)" }
            if added.isEmpty, gone.isEmpty { lines.append("The \(many) are in another order") }
        }
        compare(changes, now.changes, "change", "changes")
        compare(risks, now.risks, "risk", "risks")
        compare(checks, now.checks, "check", "checks")
        compare(items, now.items, "step", "steps")
        return lines
    }
}

// MARK: - JSON

extension ReleaseApprovals {
    /// `card.approvals` on the wire. The key is there only while the trial is on.
    var json: JSONValue {
        func date(_ date: Date) -> JSONValue { .string(SharedISO8601.plain.string(from: date)) }
        func texts(_ list: [String]) -> JSONValue { .array(list.map(JSONValue.string)) }
        return .object([
            "offers": .array(offers.map { offer in
                .object([
                    "id": .string(offer.id), "kind": .string(offer.kind.rawValue), "title": .string(offer.title),
                    "locks": texts(offer.locks), "warnings": texts(offer.warnings), "shown": offer.shown.json,
                ])
            }),
            "push": push.map { push in
                .object([
                    "state": .string(push.state.rawValue), "approval": .string(push.approval.id),
                    "by": .string(push.approval.by), "at": date(push.approval.at), "seconds_left": .int(push.secondsLeft),
                ])
            } ?? .null,
            "note": note.map(JSONValue.string) ?? .null,
            "given": .array(given.map(\.json)),
            "stopped": record.stopped.map { .object(["by": .string($0.by), "at": date($0.at)]) } ?? .null,
            "can_stop": .bool(canStop),
            "choices": .array(choices.map { choice in
                .object(["id": .string(choice.id), "kind": .string(choice.kind.rawValue), "title": .string(choice.title)])
            }),
            "run_url": runURL.map(JSONValue.string) ?? .null,
            "report": report.map(JSONValue.string) ?? .null,
            "can_close": .bool(canClose),
            "close_lock": closeLock.map(JSONValue.string) ?? .null,
        ])
    }

    /// An approval that was given, and what became of it.
    struct Given: Equatable {
        var id: String
        var kind: String
        var by: String
        var at: Date
        var state: String
        var items: [String]

        var json: JSONValue {
            .object([
                "id": .string(id), "kind": .string(kind), "by": .string(by),
                "at": .string(SharedISO8601.plain.string(from: at)), "state": .string(state),
                "items": .array(items.map(JSONValue.string)),
            ])
        }
    }

    /// Oldest first. The recipe's own comes from the recipe: another release's
    /// card may have given it.
    var given: [Given] {
        var given: [Given] = []
        if let current = recipe?.current, let approved = current.approved {
            given.append(Given(
                id: "recipe-\(current.version)", kind: Kind.recipe.rawValue, by: approved.by, at: approved.at,
                state: "In force", items: current.recipe.words))
        }
        return given + record.approvals.filter { $0.kind != Kind.recipe.rawValue }.map { approval in
            Given(
                id: approval.id, kind: approval.kind, by: approval.by, at: approval.at, state: state(approval),
                items: approval.items)
        }
    }

    private func state(_ approval: ReleaseApproval) -> String {
        if let ended = approval.ended { return "Ended. \(ended.why)" }
        if let action = record.actions.last(where: { $0.approval == approval.id }) {
            if action.kind != ReleaseAction.tag { return Self.words(action) }
            return switch action.outcome.flatMap(ReleaseAction.TagOutcome.init) {
            case .pushed: "Used: the tag was pushed"
            case .outside: "Not used: tagged outside this card"
            case .elsewhere: "Not used: the tag is at another commit"
            case .notPushed: "Ended. The tag wasn't pushed"
            case nil: "The tag is being pushed"
            }
        }
        if approval.commit != record.commit { return "Ended. It was for the commit \(approval.commit.prefix(7))" }
        if let used = approval.used, approval.items.allSatisfy(used.contains) { return "Used" }
        return approval.kind == Kind.tag.rawValue ? "Counting down" : "In force"
    }
}

extension ReleaseShown {
    var json: JSONValue {
        func texts(_ list: [String]) -> JSONValue { .array(list.map(JSONValue.string)) }
        return .object([
            "commit": .string(commit), "changes": texts(changes), "risks": texts(risks), "checks": texts(checks),
            "recipe_version": recipeVersion.map(JSONValue.int) ?? .null, "items": texts(items),
        ])
    }

    /// What a page sent back. Throws a ``ReleaseError`` for anything else.
    init(json: JSONValue?) throws {
        guard let json, let data = try? JSONEncoder().encode(json),
              let shown = try? JSONDecoder().decode(ReleaseShown.self, from: data)
        else { throw ReleaseError("shown must be what the card showed, as release-get gave it") }
        self = shown
    }
}
