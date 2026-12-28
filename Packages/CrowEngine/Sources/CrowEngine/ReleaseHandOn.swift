import CrowCore
import Foundation

/// Moves what a release leaves open to the one after it (crow#2019, ADR 0046),
/// while the trial is on:
///
/// - Stopped before its tag: its holds, questions and tests go to the next
///   plan. Its changes do too, since a plan starts at the last tag.
/// - Closed after the deploy: its open tests go to the next release.
/// - A later version was tagged: it is marked replaced, and its open tests go
///   to that one. Not while it still deploys.
///
/// A check that waits for a date goes with its test, and its time counts from
/// when that release is live. One whose test stays is no longer needed
/// (crow#2021).
///
/// Each thing keeps where it went, and the new one where it came from, so
/// doing it again moves nothing twice. When there is no next release yet, the
/// next plan takes it. It is done in the transaction of what caused it.
enum ReleaseHandOn {
    /// - Parameter id: the release that was planned, stopped, closed, tagged,
    ///   or whose deploy ended.
    static func run(_ id: ReleaseID, in store: ReleaseStore.Transaction, now: Date) throws {
        guard let record = try store.record(id) else { return }
        let series = store.records().records.filter { $0.isInSeries(with: record) }.sorted { $0.createdAt < $1.createdAt }

        for source in series {
            if let stopped = source.stopped, stopped.movedTo == nil, !source.isTagged {
                let next = series.first {
                    $0.id != source.id && $0.stopped == nil && $0.stage(at: now) == .planned && $0.watch?.tag == nil
                        && ($0.createdAt > source.createdAt || $0.plannedAt > stopped.at)
                }
                if let next { try moveStopped(source.id, to: next.id, among: series, in: store, now: now) }
            } else if source.closed != nil, source.leavesTests {
                let next = series.first {
                    $0.id != source.id && $0.createdAt > source.createdAt && $0.stopped == nil && $0.closed == nil && $0.replaced == nil
                }
                if let next { try moveTests(source.id, to: next.id, because: "\(source.id) was closed without testing", in: store, now: now) }
            }
        }

        func seen(_ record: ReleaseRecord) -> Date { record.watch?.tag?.seenAt ?? .distantPast }
        let tagged = series.filter(\.isTagged).sorted { (seen($0), $0.createdAt) < (seen($1), $1.createdAt) }
        guard let index = tagged.firstIndex(where: { $0.id == record.id }) else { return }
        // The one before it, and itself when a later tag came during its deploy.
        for source in [index - 1, index] where source >= 0 && source + 1 < tagged.count {
            let old = tagged[source]
            guard old.closed == nil, old.replaced == nil, ![.deploying, .unread].contains(old.stage(at: now)) else { continue }
            // Skip those that were replaced themselves.
            guard let next = tagged[(source + 1)...].first(where: { $0.replaced == nil }) else { continue }
            guard var changed = try store.record(ReleaseID(old.id)) else { continue }
            changed.replaced = ReleaseReplaced(by: next.id, at: now)
            changed.endApprovals("\(next.version) replaced this release", by: nil, at: now) {
                [ReleaseApproval.Kind.tests.rawValue, ReleaseApproval.Kind.reads.rawValue].contains($0.kind)
            }
            try store.save(changed)
            try moveTests(old.id, to: next.id, because: "\(next.id) replaced \(old.id)", in: store, now: now)
            CrowLog.info("[release] \(old.id): replaced by \(next.id)")
        }
    }

    /// The start someone chose for a release that was stopped: the next plan
    /// starts there too, or the changes before a newer tag would be lost.
    static func start(of id: ReleaseID, in store: ReleaseStore.Transaction) -> ReleasePlanner.Start? {
        store.records().records
            .filter {
                $0.stopped != nil && $0.stopped?.movedTo == nil && !$0.isTagged && $0.sinceChosen && $0.repo == id.repo
                    && (try? ReleaseID($0.id))?.tagPattern == id.tagPattern
            }
            .max { $0.createdAt < $1.createdAt }
            .map { ReleasePlanner.Start(name: $0.since, commit: $0.sinceCommit) }
    }

    // MARK: - Moving

    private static func moveStopped(
        _ from: String, to: String, among series: [ReleaseRecord], in store: ReleaseStore.Transaction, now: Date
    ) throws {
        guard var old = try store.record(ReleaseID(from)), var next = try store.record(ReleaseID(to)) else { return }
        let shipped = Set(series.filter(\.isTagged).flatMap { $0.changes.map(\.id) })
        /// Where something about `change` belongs in the next plan: nil when
        /// that change is out already.
        func place(_ change: String?, _ text: String) -> (change: String?, text: String)? {
            guard let change else { return (nil, text) }
            if let same = next.change(named: change) { return (same.id, text) }
            // Not listed there, and not known to be out: it holds the release.
            return shipped.contains(change) ? nil : (nil, "\(change): \(text)")
        }
        var moved: [String] = []
        for index in old.holds.indices where old.holds[index].cleared == nil {
            let hold = old.holds[index]
            guard let place = place(hold.change, hold.reason) else { continue }
            old.holds[index].movedTo = next.id
            guard !next.openHolds.contains(where: { $0.change == place.change && $0.reason == place.text }) else { continue }
            var copy = ReleaseHold(
                id: "h\(next.holds.count + 1)", change: place.change, reason: place.text, at: now, session: hold.session)
            copy.from = old.id
            next.holds.append(copy)
            moved.append("Hold: \(place.text)")
        }
        for index in old.questions.indices where old.questions[index].cleared == nil {
            let question = old.questions[index]
            guard let place = place(question.change, question.question) else { continue }
            old.questions[index].movedTo = next.id
            guard !next.openQuestions.contains(where: { $0.change == place.change && $0.question == place.text }) else { continue }
            var copy = ReleaseQuestion(
                id: "q\(next.questions.count + 1)", change: place.change, question: place.text, at: now, session: question.session)
            copy.from = old.id
            next.questions.append(copy)
            moved.append("Question: \(place.text)")
        }
        moved += tests(&old, to: &next, because: "\(old.id) was stopped", now: now)
        old.stopped?.movedTo = next.id
        if !moved.isEmpty {
            next.tell("\(old.id) was stopped, and this moved to \(next.id):\n" + moved.map { "- \($0)" }.joined(separator: "\n"), at: now)
        }
        try store.save(next)
        try store.save(old)
        CrowLog.info("[release] \(old.id): stopped, so \(moved.count) open things moved to \(next.id)")
    }

    private static func moveTests(
        _ from: String, to: String, because why: String, in store: ReleaseStore.Transaction, now: Date
    ) throws {
        guard var old = try store.record(ReleaseID(from)), old.leavesTests,
              var next = try store.record(ReleaseID(to)) else { return }
        let moved = tests(&old, to: &next, because: why, now: now)
        if !moved.isEmpty {
            next.tell("\(why), and its open tests moved to \(next.id):\n" + moved.map { "- \($0)" }.joined(separator: "\n"), at: now)
        }
        try store.save(next)
        try store.save(old)
    }

    /// Moves the open tests. One the next release has by the same name is the
    /// same test, and so is a check that waits for a date.
    private static func tests(_ old: inout ReleaseRecord, to next: inout ReleaseRecord, because why: String, now: Date) -> [String] {
        var moved: [String] = []
        for index in old.tests.indices where old.tests[index].isOpen {
            let test = old.tests[index]
            old.tests[index].movedTo = next.id
            guard !next.tests.contains(where: { $0.title == test.title }) else { continue }
            let number = next.tests.compactMap { Int($0.id.dropFirst()) }.max() ?? 0
            var copy = ReleaseTest(id: "t\(number + 1)", title: test.title)
            copy.note = test.note
            copy.effects = test.effects
            copy.does = test.does
            copy.from = old.id
            next.tests.append(copy)
            moved.append("Test: \(test.title)")
        }
        guard var checks = old.later else { return moved }
        var later = next.later ?? []
        for index in checks.indices where checks[index].isOpen {
            let check = checks[index]
            checks[index].endRuns(at: now)
            guard old.tests.contains(where: { $0.title == check.test && $0.movedTo == next.id }) else {
                checks[index].result = .notNeeded
                checks[index].at = now
                checks[index].note = "\(why), and the test it belongs to is no longer open"
                continue
            }
            checks[index].movedTo = next.id
            guard !later.contains(where: { $0.name == check.name }) else { continue }
            let number = later.compactMap { Int($0.id.dropFirst()) }.max() ?? 0
            var copy = ReleaseLater(id: "l\(number + 1)", name: check.name, test: check.test, days: check.days)
            copy.what = check.what
            copy.byPerson = check.byPerson
            copy.from = old.id
            later.append(copy)
            moved.append("Check, \(ReleaseApprovals.count(check.days, "day")) after \(next.id) is live: \(check.label)")
        }
        old.later = checks
        next.later = later.isEmpty ? next.later : later
        return moved
    }
}

extension ReleaseRecord {
    /// It has tests, or checks that wait for a date, for the next release.
    fileprivate var leavesTests: Bool { !openTests.isEmpty || !openLater.isEmpty }
}
