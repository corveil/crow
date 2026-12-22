import Foundation

/// How a PR's review went, kept for good (crow#1911): the review rounds Crow
/// started, the failing verdicts it prompted the work session to fix, and the
/// agent turns each side took.
///
/// It lives in the store's per-PR map (`StoreData.prRoundHistory`), written
/// whether or not debug mode shows it, and nothing prunes it.
/// ``ReviewRoundLedger`` stays the round budget's own record, with its own
/// 90-day retention; this one decides nothing. Every field is optional: nil is
/// "not recorded" (a PR from before Crow counted it), never zero.
public struct PRRoundHistory: Codable, Sendable, Equatable {
    /// Every review round Crow has started on the PR. Unlike
    /// ``ReviewRoundLedger/started`` it keeps counting when the ledger was
    /// pruned and started over.
    public var reviewRounds: Int?
    /// The failing verdicts Crow gave a session a prompt for, each once, in
    /// the order they came (``PRFixVerdict/id``). Kept as ids rather than a
    /// count, so a cooldown re-fire, a `crowd` restart or a second session on
    /// the PR can't count one twice.
    public var fixVerdicts: [String]?
    /// Agent turns of each review session on the PR, keyed by session UUID
    /// string. Per session, so recording one again replaces its count.
    public var reviewTurns: [String: Int]?
    /// The same for the work sessions on the PR.
    public var workTurns: [String: Int]?

    public init(
        reviewRounds: Int? = nil, fixVerdicts: [String]? = nil,
        reviewTurns: [String: Int]? = nil, workTurns: [String: Int]? = nil
    ) {
        self.reviewRounds = reviewRounds
        self.fixVerdicts = fixVerdicts
        self.reviewTurns = reviewTurns
        self.workTurns = workTurns
    }

    /// Times the PR went back for fixes: the distinct verdicts counted.
    public var fixRounds: Int? { fixVerdicts?.count }

    /// Take over a change of the PR's ledger from `before` started rounds to
    /// `after`. Adds the difference, so a ledger that started over at 0 after
    /// its retention adds to the history instead of resetting it.
    public mutating func noteReviewRounds(before: Int, after: Int) {
        reviewRounds = max((reviewRounds ?? before) + max(0, after - before), after)
    }

    /// Count `verdict`. False when it was counted already.
    @discardableResult
    public mutating func noteFix(_ verdict: PRFixVerdict) -> Bool {
        guard fixVerdicts?.contains(verdict.id) != true else { return false }
        fixVerdicts = (fixVerdicts ?? []) + [verdict.id]
        return true
    }

    /// Record that `sessionID`, on `side`, has taken `turns` turns in all.
    /// False when nothing changed: a count never goes down.
    @discardableResult
    public mutating func noteTurns(_ turns: Int, sessionID: UUID, side: Side) -> Bool {
        let key = sessionID.uuidString
        var counts = (side == .review ? reviewTurns : workTurns) ?? [:]
        guard turns > (counts[key] ?? 0) else { return false }
        counts[key] = turns
        switch side {
        case .review: reviewTurns = counts
        case .work: workTurns = counts
        }
        return true
    }

    /// Which side of the PR a session is on.
    public enum Side: Sendable, Equatable {
        case review
        case work

        /// Nil for a Manager or a job, which are on neither.
        public init?(kind: SessionKind) {
            switch kind {
            case .review: self = .review
            case .work: self = .work
            default: return nil
            }
        }
    }
}

/// One failing verdict on a PR, whichever way it was given (crow#1911).
public enum PRFixVerdict: Sendable, Equatable {
    /// A GitHub change request, told apart by when it was submitted.
    case changesRequested(at: Date)
    /// A failed self-review of a head (CROW-1767).
    case selfReviewFailed(headSha: String)

    /// What ``PRRoundHistory/fixVerdicts`` stores. Whole seconds, GitHub's
    /// own precision.
    public var id: String {
        switch self {
        case .changesRequested(let at): "changes-requested@\(Int(at.timeIntervalSince1970))"
        case .selfReviewFailed(let sha): "self-review@\(sha)"
        }
    }

    /// The failing verdict `status` shows now, for a prompt the operator sends
    /// by hand. A change request wins over a failed self-review, as it blocks
    /// the merge on GitHub too. Nil when neither is there.
    public init?(status: PRStatus) {
        if status.reviewStatus == .changesRequested, let at = status.lastChangesRequestedAt {
            self = .changesRequested(at: at)
        } else if status.selfReviewState == .failing, let sha = status.headSha, !sha.isEmpty {
            self = .selfReviewFailed(headSha: sha)
        } else {
            return nil
        }
    }
}

/// A PR's counts as a session row shows them (crow#1911). Nil is "not
/// recorded".
public struct PRRoundSummary: Sendable, Equatable {
    public var reviewRounds: Int?
    public var fixRounds: Int?
    public var reviewTurns: Int?
    public var workTurns: Int?

    /// Nil when nothing is recorded for the PR. `ledger` is the round
    /// budget's record, read for a PR whose rounds all came before the
    /// history existed.
    public init?(history: PRRoundHistory?, ledger: ReviewRoundLedger?) {
        let started = ledger.map(\.started).flatMap { $0 > 0 ? $0 : nil }
        reviewRounds = [history?.reviewRounds, started].compactMap { $0 }.max()
        fixRounds = history?.fixRounds
        reviewTurns = history?.reviewTurns.map { $0.values.reduce(0, +) }
        workTurns = history?.workTurns.map { $0.values.reduce(0, +) }
        if reviewRounds == nil, fixRounds == nil, reviewTurns == nil, workTurns == nil { return nil }
    }
}
