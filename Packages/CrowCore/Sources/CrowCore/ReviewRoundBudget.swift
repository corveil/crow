import Foundation

// MARK: - Cross-model review and the review round budget (crow#1816)
//
// Mechanics live in crowd, judgment in the `crow-review-pr` skill. These are
// the mechanics' pure rules: which agent reviews a PR, how many review rounds
// Crow may start on it by itself, and what Crow says when it stops.

/// The review rounds Crow has started on one PR (crow#1816), kept on its
/// `.pr` links (``SessionLink/reviewRounds``) so a `crowd` restart can't
/// reset the count, and in the store's per-PR map so the retention reaper
/// deleting every session that links the PR can't either.
public struct ReviewRoundLedger: Codable, Sendable, Equatable {
    /// Review rounds Crow has started on the PR, by any path: a requested
    /// review, a self-review, or the operator's `crow start-review`.
    public var started: Int
    /// The budget in force when Crow last said on the PR that the budget was
    /// spent (its "review budget spent" comment posted). Nil until then. A
    /// different budget, from the workspace changing it, makes the notice due
    /// again.
    public var spentNoticeBudget: Int?
    /// The size the growth stop measures from
    /// (``ReviewGrowth/isStop(lines:baseline:round:)``): the PR's diff size
    /// in the first round Crow could measure it (round 1, unless the PR's
    /// first rounds ran before Crow recorded sizes), replaced by the size in
    /// each round the operator starts by hand
    /// (``ReviewKickoffOrigin/resetsGrowthBaseline``). Nil until then.
    public var baseline: ReviewDiffBaseline?
    /// When Crow last wrote the ledger. The store's per-PR map drops a PR
    /// Crow hasn't touched for ``retention`` (``pruned(_:now:)``). Nil on a
    /// ledger written before Crow recorded it.
    public var updatedAt: Date?

    public init(
        started: Int, spentNoticeBudget: Int? = nil, baseline: ReviewDiffBaseline? = nil, updatedAt: Date? = nil
    ) {
        self.started = started
        self.spentNoticeBudget = spentNoticeBudget
        self.baseline = baseline
        self.updatedAt = updatedAt
    }

    /// This ledger and `other` as one: the most rounds, and otherwise the
    /// copy Crow wrote last, filling in what it lacks from the other. Crow
    /// writes every copy together, so the copies only differ when one was
    /// lost, or sits on a link that was added or restored after the other
    /// was written. The newest copy wins the baseline, so an older copy can't
    /// bring back a baseline an operator round replaced. A copy with no
    /// `updatedAt` counts as the older one.
    public func merging(_ other: ReviewRoundLedger) -> ReviewRoundLedger {
        let otherIsNewer = (other.updatedAt ?? .distantPast) > (updatedAt ?? .distantPast)
        let (newer, older) = otherIsNewer ? (other, self) : (self, other)
        return ReviewRoundLedger(
            started: max(started, other.started),
            spentNoticeBudget: newer.spentNoticeBudget ?? older.spentNoticeBudget,
            baseline: newer.baseline ?? older.baseline,
            updatedAt: newer.updatedAt ?? older.updatedAt)
    }

    /// How long the store's per-PR map keeps a PR Crow hasn't written to:
    /// 90 days. A session that still links the PR keeps its own copy on the
    /// link; once the reaper has deleted those too, a PR Crow comes back to
    /// after this long starts its count over.
    public static let retention: TimeInterval = 90 * 24 * 60 * 60

    /// `ledgers` without the entries Crow last wrote more than ``retention``
    /// before `now`. An entry with no `updatedAt` is kept.
    public static func pruned(_ ledgers: [String: ReviewRoundLedger], now: Date) -> [String: ReviewRoundLedger] {
        let cutoff = now.addingTimeInterval(-retention)
        return ledgers.filter { _, ledger in
            guard let updatedAt = ledger.updatedAt else { return true }
            return updatedAt >= cutoff
        }
    }
}

/// A PR's diff size in one review round (crow#1816): the lines it adds plus
/// the lines it deletes against its merge-base with the base branch, the
/// count `git diff --shortstat origin/<base>...HEAD` gives and GitHub reports
/// as the PR's `additions` and `deletions`.
public struct ReviewDiffBaseline: Codable, Sendable, Equatable {
    /// The round the size was measured in.
    public var round: Int
    /// Lines added plus lines deleted.
    public var lines: Int

    public init(round: Int, lines: Int) {
        self.round = round
        self.lines = lines
    }

    /// The `--baseline` argument's text, `<lines>@<round>`: `120@1` is 120
    /// changed lines, measured in round 1.
    public var token: String { "\(lines)@\(round)" }

    /// Reads ``token``. Nil for anything else.
    public init?(token: String) {
        let parts = token.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, let lines = Int(parts[0]), let round = Int(parts[1]),
              lines >= 0, round >= 1 else { return nil }
        self.init(round: round, lines: lines)
    }
}

/// The growth stop (crow#1816): a review loop that keeps making the diff
/// larger is handed to a person instead of reviewed again.
public enum ReviewGrowth {
    /// The diff must have grown by more than this share of the baseline…
    public static let thresholdPercent = 25
    /// …and by at least this many changed lines, so a small PR isn't stopped
    /// for a few lines.
    public static let minimumLines = 40

    /// Whether a diff of `lines` in round `round` has grown past the stop
    /// from `baseline`. Never in the round the baseline was measured in, so a
    /// missing baseline can't read as "no growth": the caller has none to
    /// pass, and says so.
    public static func isStop(lines: Int, baseline: ReviewDiffBaseline, round: Int) -> Bool {
        guard baseline.round < round else { return false }
        let grown = lines - baseline.lines
        return grown >= minimumLines && grown * 100 > baseline.lines * thresholdPercent
    }
}

/// What Crow tells a review round about itself (crow#1816), appended to the
/// review skill's arguments after the PR URL. crowd decides every value; the
/// skill reads them and doesn't measure or remember anything itself.
public struct ReviewRoundArguments: Sendable, Equatable {
    public var round: Int
    /// The budget in force, or nil when the PR's repo has none (crow#1894).
    public var budget: Int?
    /// The PR's diff size now, or nil when GitHub didn't report it.
    public var diffLines: Int?
    /// The size the growth stop measures from, or nil when Crow has none.
    public var baseline: ReviewDiffBaseline?
    /// Whether the diff has grown past the stop since the baseline.
    public var growthStop: Bool
    /// Whether this round's size replaces the PR's baseline: a round the
    /// operator starts, measured (``ReviewKickoffOrigin/resetsGrowthBaseline``).
    /// Otherwise the round records ``baseline`` only when the PR has none.
    public var replacesBaseline: Bool

    public init(
        round: Int, budget: Int?, diffLines: Int?, baseline: ReviewDiffBaseline?, growthStop: Bool,
        replacesBaseline: Bool = false
    ) {
        self.round = round
        self.budget = budget
        self.diffLines = diffLines
        self.baseline = baseline
        self.growthStop = growthStop
        self.replacesBaseline = replacesBaseline
    }

    /// The arguments for a round, from the PR's ledger before it starts, its
    /// diff size now and who asked for it. The first round Crow can measure
    /// records the baseline (see ``ReviewRoundLedger/baseline``). A round
    /// the operator starts measures from its own size: it is the operator
    /// accepting the diff as it is now, so it never gets the growth stop, and
    /// later rounds measure from it.
    public init(
        round: Int, budget: Int?, diffLines: Int?, ledger: ReviewRoundLedger?, origin: ReviewKickoffOrigin
    ) {
        let measuredHere = diffLines.map { ReviewDiffBaseline(round: round, lines: $0) }
        let replaces = origin.resetsGrowthBaseline && measuredHere != nil
        let baseline = replaces ? measuredHere : (ledger?.baseline ?? measuredHere)
        let stop = diffLines.flatMap { lines in
            baseline.map { ReviewGrowth.isStop(lines: lines, baseline: $0, round: round) }
        } ?? false
        self.init(
            round: round, budget: budget, diffLines: diffLines, baseline: baseline, growthStop: stop,
            replacesBaseline: replaces)
    }

    /// `--round 2/3 --diff 190 --baseline 120@1 --growth-stop`, with
    /// `--round 2` when there is no budget (crow#1894). `--diff` and
    /// `--baseline` are left out when unknown, `--growth-stop` when it
    /// didn't fire.
    public var rendered: String {
        var parts = ["--round", budget.map { "\(round)/\($0)" } ?? "\(round)"]
        if let diffLines { parts += ["--diff", "\(diffLines)"] }
        if let baseline { parts += ["--baseline", baseline.token] }
        if growthStop { parts.append("--growth-stop") }
        return parts.joined(separator: " ")
    }
}

/// Who asked for a review round. The budget stops every round but the
/// operator's own, which always runs and also resets the growth stop's
/// baseline.
public enum ReviewKickoffOrigin: String, Sendable, Equatable {
    /// The auto-review watcher, for a review request in an `autoReviewRepos`
    /// repo.
    case requested
    /// The self-review kickoff, for the viewer's own PR in a `selfReviewRepos`
    /// repo (CROW-1767).
    case selfReview
    /// An agent through the Crow MCP server's `start_review` tool. An agent
    /// asking is not the operator deciding, so the budget binds it.
    case mcp
    /// An agent in a work, review or job session, through `crow start-review`
    /// (crow#1916). Bound like `mcp`, for the same reason.
    case agent
    /// The operator: `crow start-review` from their own terminal or a Manager
    /// session, or the Reviews board.
    case `operator`

    /// Who a `start-review` request comes from, by the session that sent it.
    public static func forCaller(_ caller: UUID?, sessions: [Session]) -> ReviewKickoffOrigin {
        SessionLineage.isAgentSession(caller, sessions: sessions) ? .agent : .operator
    }

    /// Whether the budget can stop the round: every origin but the operator.
    public var isBoundByBudget: Bool { self != .operator }

    /// Whether the round's diff size becomes the PR's new growth-stop
    /// baseline: only the operator's. Starting a round by hand is the
    /// documented way past a growth stop.
    public var resetsGrowthBaseline: Bool { self == .operator }
}

/// How many review rounds Crow starts on a PR by itself (crow#1816).
///
/// Off unless the workspace that claims the PR's repo turns it on
/// (``WorkspaceInfo/reviewRoundBudgetEnabled``, crow#1894). Off is a nil
/// budget: no cap, no hold and no notice, while rounds are still counted.
///
/// When on, the budget is ``standardBudget`` rounds, or the workspace's own
/// number (``WorkspaceInfo/reviewRoundBudget``, crow#1885), resolved by the
/// PR's repo slug (``AppConfig/reviewRoundBudget(forRepoSlug:)``). Past the
/// budget Crow starts no further requested, self-review or MCP round, and says
/// so on the PR. Hitting the limit is **not** approval: Crow never sets the
/// `crow/review` status for it, so a self-review's merge gate stays shut. A
/// round the operator starts by hand still runs.
public enum ReviewRoundBudget {
    /// The budget of a workspace that turns it on without setting a number.
    public static let standardBudget = 3
    /// The range a workspace's budget may be set to (crow#1885). The CLI and
    /// the RPC reject anything else; a hand-edited value outside it decodes
    /// as unset.
    public static let configurableRange = 1...20

    /// Marks Crow's "review budget spent" comment, so it can be found again.
    public static let spentCommentMarker = "<!-- crow:review-budget-spent -->"
    /// How long Crow waits before it tries again to post a "budget spent"
    /// notice that failed. The PR stays held meanwhile, so a failing `gh`
    /// call isn't repeated on every poll.
    public static let noticeRetryInterval: TimeInterval = 60 * 60

    /// Whether Crow may start another round, and which one it would be.
    public enum Gate: Equatable, Sendable {
        /// Start round `round` of `budget`, nil when there is none. Past the
        /// budget only for the operator, whose request always runs.
        case start(round: Int, budget: Int?)
        /// A round the budget binds was asked for, and `started` rounds
        /// already used the `budget`. Start nothing.
        case spent(started: Int, budget: Int)
    }

    /// The decision for one kickoff. `started` is the rounds Crow has already
    /// started on the PR, and `budget` the one in force for its repo, nil when
    /// it is off: then every round starts.
    public static func gate(
        started: Int, origin: ReviewKickoffOrigin, budget: Int? = standardBudget
    ) -> Gate {
        if let budget, origin.isBoundByBudget, started >= budget {
            return .spent(started: started, budget: budget)
        }
        return .start(round: started + 1, budget: budget)
    }

    /// Whether an automatic kickoff for this PR can be skipped before anything
    /// is fetched: the budget is spent, and Crow has said so for this budget
    /// or is waiting to try again (`noticeRetryAfter`, later than `now`)
    /// after the notice failed to post. Without it the auto-review watcher
    /// would fetch the PR every poll only to stop again. When the workspace's
    /// budget changes, the kickoff goes through to decide again. With no budget
    /// (nil) nothing is held.
    public static func isHeld(
        ledger: ReviewRoundLedger?, budget: Int? = standardBudget,
        noticeRetryAfter: Date? = nil, now: Date = Date()
    ) -> Bool {
        guard let ledger, let budget else { return false }
        guard ledger.started >= budget else { return false }
        if ledger.spentNoticeBudget == budget { return true }
        return noticeRetryAfter.map { now < $0 } ?? false
    }

    /// The comment Crow posts on a PR whose budget is spent. It is Crow's
    /// verdict on the loop, not on the code, and it says plainly that it is
    /// not an approval. It names no command: agents on the author's machine read
    /// it too, and ran the one it used to name (crow#1916).
    public static func spentComment(started: Int, budget: Int) -> String {
        let rounds = started == 1 ? "1 review round" : "\(started) review rounds"
        return """
        ## Crow review: budget spent

        Crow has started \(rounds) on this pull request, and its budget is \(budget). It will not start another review by itself.

        **This is not an approval.** Crow has not set `crow/review` for this head: a person decides what happens next. The reviewer can review it themselves, or start one more round by hand on their own Crow. That round also takes the diff as it is now as the size the growth stop measures from, so it can approve.

        \(spentCommentMarker)
        """
    }
}

/// Which agent reviews a PR when its workspace turns on
/// ``WorkspaceInfo/crossModelReview`` (crow#1816): the other model family
/// from the one that wrote it.
public enum CrossModelReview {
    /// The agent from the other model family, or nil when `agent` has none.
    /// Claude Code and Codex review each other.
    public static func counterpart(of agent: AgentKind) -> AgentKind? {
        switch agent {
        case .claudeCode: return .codex
        case .codex: return .claudeCode
        default: return nil
        }
    }

    /// The agent to review a PR.
    ///
    /// - Parameters:
    ///   - configured: the review agent Crow would use anyway
    ///     (`agentsByKind.review`, else the default agent).
    ///   - author: the agent of the PR's owning local work session, or nil
    ///     when no local work session owns the PR.
    ///   - enabled: the owning workspace's ``WorkspaceInfo/crossModelReview``.
    public static func reviewAgent(configured: AgentKind, author: AgentKind?, enabled: Bool) -> AgentKind {
        guard enabled, let author, let other = counterpart(of: author) else { return configured }
        return other
    }
}
