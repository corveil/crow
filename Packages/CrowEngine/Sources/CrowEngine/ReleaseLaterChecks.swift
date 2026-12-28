import CrowCore
import CrowIPC
import Foundation

/// Where a check that waits for a date stands (crow#2021, ADR 0046). Worked out
/// from the record alone, so the clock, the card and a session that asks can't
/// disagree.
struct ReleaseLaterState: Equatable {
    enum Kind: String, CaseIterable {
        /// The release isn't live yet, or the operator hasn't gone on to test it.
        case waits
        /// Its time hasn't come.
        case later
        /// Due, and no approval covers it.
        case approval
        /// Due, and only a person can do it.
        case person
        /// Due and covered: Crow starts a session for it.
        case due
        case running
        /// Its session waits for an AWS sign-in.
        case aws
        /// Several sessions had it, and none said how it went.
        case stuck
        /// The release is over, and no later one has taken it yet.
        case held
        case passed, failed, skipped
        case notNeeded = "not_needed"
        case moved
    }

    /// A start or a result this long after its time is called late.
    static let lateAfter: TimeInterval = 3600
    /// Sessions that may end without a result before the operator is told.
    static let tries = 3

    var kind: Kind
    var due: Date?
    /// How long after its time it was started, or got its result; nil in time.
    var late: TimeInterval?

    /// `2 hours`, `3 days`.
    static func words(_ time: TimeInterval) -> String {
        time < 48 * 3600
            ? ReleaseApprovals.count(max(1, Int(time / 3600)), "hour") : ReleaseApprovals.count(Int(time / (24 * 3600)), "day")
    }
}

extension ReleaseLater {
    /// The check in words, for the operator.
    var label: String {
        let text = what ?? name
        return text.count > 200 ? text.prefix(199) + "…" : text
    }

    /// The sessions that had it and ended without a result.
    var triesDone: Int { (runs ?? []).count { $0.openedAt != nil && $0.endedAt != nil } }

    mutating func endRuns(at now: Date) {
        for index in (runs ?? []).indices where runs?[index].endedAt == nil { runs?[index].endedAt = now }
    }
}

extension ReleaseRecord {
    /// Nothing more is checked for it.
    var isOver: Bool { isClosed || replaced != nil || stopped != nil }

    /// It is out, and may be tested. With a failed check the operator says so on
    /// the card, or a test ran since.
    func isTestable(at now: Date) -> Bool {
        guard stage(at: now) == .out, let watch else { return false }
        guard [.liveWithFailedCheck, .publishedWithFailedCheck].contains(watch.state) else { return true }
        return choices?.contains { $0.kind == .test && $0.since == watch.since } == true || tests.contains { $0.result != nil }
    }

    /// When a later check is due; nil while the release isn't live.
    func due(_ check: ReleaseLater) -> Date? {
        outcomeAt?.addingTimeInterval(TimeInterval(check.days) * 24 * 3600)
    }

    /// Whether an approval names the test this check belongs to.
    func covers(_ check: ReleaseLater) -> Bool {
        guard let test = tests.first(where: { $0.title == check.test }), test.movedTo == nil, test.result != "skipped" else { return false }
        return approval(test.onlyReads ? .reads : .tests, covering: test.words) != nil
    }

    func state(of check: ReleaseLater, at now: Date) -> ReleaseLaterState {
        if check.movedTo != nil { return .init(kind: .moved) }
        let out = stage(at: now) == .out
        let due = out ? due(check) : nil
        func state(_ kind: ReleaseLaterState.Kind, _ at: Date?) -> ReleaseLaterState {
            let late = due.flatMap { due in at.map { $0.timeIntervalSince(due) } }.flatMap { $0 > ReleaseLaterState.lateAfter ? $0 : nil }
            return .init(kind: kind, due: due, late: late)
        }
        switch check.result {
        case .passed: return state(.passed, check.at)
        case .failed: return state(.failed, check.at)
        case .skipped: return state(.skipped, nil)
        case .notNeeded: return state(.notNeeded, nil)
        case nil: break
        }
        if isOver { return state(.held, nil) }
        if let run = check.openRun { return state(run.waitsForAWS == true ? .aws : .running, run.startedAt) }
        guard let due, isTestable(at: now) else { return state(.waits, nil) }
        if due > now { return state(.later, nil) }
        if check.byPerson == true { return state(.person, now) }
        if !covers(check) { return state(.approval, now) }
        return state(check.triesDone >= ReleaseLaterState.tries ? .stuck : .due, now)
    }

    /// What the later checks need of the operator besides an approval that the
    /// card offers. The words stay the same while nothing changes: the Inbox
    /// goes by them, and shows each once.
    func laterNeeds(at now: Date) -> [(id: String, text: String, since: Date)] {
        (later ?? []).compactMap { check in
            let state = state(of: check, at: now), since = state.due ?? plannedAt
            switch state.kind {
            case .failed where check.seenAt == nil:
                return (check.id, "A later check failed: \(check.label)" + (check.note.map { ". \($0)" } ?? ""), check.at ?? since)
            case .person:
                return (check.id, "Check this yourself: \(check.label)", since)
            case .stuck:
                return (check.id, "Crow started \(ReleaseLaterState.tries) sessions for a later check, and none said how it went: \(check.label)",
                        check.runs?.compactMap(\.endedAt).max() ?? since)
            case .approval where !tests.contains(where: { $0.title == check.test && $0.isOpen }):
                // Its test isn't open, so the card offers no approval for it.
                return (check.id, "No approval covers a later check any more. Say how it went, or skip it: \(check.label)", since)
            case .due where check.problem != nil && now.timeIntervalSince(since) > ReleaseLaterState.lateAfter:
                return (check.id, "Crow can't start a session for a later check: \(check.label). \(check.problem ?? "")", since)
            default: return nil
            }
        }
    }

    /// Crow can close it: it is out, and every check has a result that is no
    /// failure. Returns when the last one came.
    func isDoneSince(at now: Date) -> Date? {
        // Commands that would roll it back are about to be approved, or were.
        guard !isOver, isTestable(at: now), rollback == nil else { return nil }
        let tests = tests.filter { $0.movedTo == nil }, later = (later ?? []).filter { $0.movedTo == nil }
        guard !(tests.isEmpty && later.isEmpty), tests.allSatisfy({ $0.result != nil && $0.result != "failed" }),
              later.allSatisfy({ $0.result != nil && $0.result != .failed }) else { return nil }
        return (tests.compactMap(\.at) + later.compactMap(\.at)).max() ?? plannedAt
    }

    /// The later checks as the card and `crow release show` give them.
    func laterJSON(at now: Date) -> JSONValue {
        func date(_ date: Date?) -> JSONValue { date.map { .string(SharedISO8601.plain.string(from: $0)) } ?? .null }
        func text(_ text: String?) -> JSONValue { text.map(JSONValue.string) ?? .null }
        let needs = laterNeeds(at: now)
        return .array((later ?? []).map { check in
            let state = state(of: check, at: now)
            return .object([
                "id": .string(check.id), "name": .string(check.name), "what": .string(check.what ?? check.name),
                "test": .string(check.test), "days": .int(check.days), "by_person": .bool(check.byPerson == true),
                "state": .string(state.kind.rawValue), "due_at": date(state.due), "late": text(state.late.map(ReleaseLaterState.words)),
                "at": date(check.at), "note": text(check.note), "by": text(check.by), "seen": .bool(check.seenAt != nil),
                "session": text(check.openRun?.session), "problem": text(check.problem),
                "asks": text(needs.first { $0.id == check.id }?.text),
                "from": text(check.from), "moved_to": text(check.movedTo),
            ])
        })
    }
}
