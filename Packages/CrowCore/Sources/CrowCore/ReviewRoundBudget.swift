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
    /// The budget in force when Crow last said the budget was spent (the
    /// `crow:needs-human` label and the "review budget spent" comment). Nil
    /// until then. A different budget, from `crow:high-risk` coming or going,
    /// makes the notice due again.
    public var spentNoticeBudget: Int?
    /// The PR's diff size the first time Crow started a round and could
    /// measure it: round 1, unless the PR's first rounds ran before Crow
    /// recorded sizes. The growth stop measures from it
    /// (``ReviewGrowth/isStop(lines:baseline:round:)``). Nil until then.
    public var baseline: ReviewDiffBaseline?

    public init(started: Int, spentNoticeBudget: Int? = nil, baseline: ReviewDiffBaseline? = nil) {
        self.started = started
        self.spentNoticeBudget = spentNoticeBudget
        self.baseline = baseline
    }

    /// This ledger and `other` as one: the most rounds, the latest notice,
    /// and the earliest baseline. Crow writes every copy together, so the
    /// copies only differ when one was lost or written by an older Crow.
    public func merging(_ other: ReviewRoundLedger) -> ReviewRoundLedger {
        let notices = [spentNoticeBudget, other.spentNoticeBudget].compactMap { $0 }
        let baselines = [baseline, other.baseline].compactMap { $0 }
        return ReviewRoundLedger(
            started: max(started, other.started),
            spentNoticeBudget: notices.max(),
            baseline: baselines.min { $0.round < $1.round })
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
    public var budget: Int
    /// The PR's diff size now, or nil when GitHub didn't report it.
    public var diffLines: Int?
    /// The size the growth stop measures from, or nil when Crow has none.
    public var baseline: ReviewDiffBaseline?
    /// Whether the diff has grown past the stop since the baseline.
    public var growthStop: Bool

    public init(round: Int, budget: Int, diffLines: Int?, baseline: ReviewDiffBaseline?, growthStop: Bool) {
        self.round = round
        self.budget = budget
        self.diffLines = diffLines
        self.baseline = baseline
        self.growthStop = growthStop
    }

    /// The arguments for a round, from the PR's ledger before it starts and
    /// its diff size now. The first round Crow can measure records the
    /// baseline (see ``ReviewRoundLedger/baseline``).
    public init(round: Int, budget: Int, diffLines: Int?, ledger: ReviewRoundLedger?) {
        let baseline = ledger?.baseline ?? diffLines.map { ReviewDiffBaseline(round: round, lines: $0) }
        let stop = diffLines.flatMap { lines in
            baseline.map { ReviewGrowth.isStop(lines: lines, baseline: $0, round: round) }
        } ?? false
        self.init(round: round, budget: budget, diffLines: diffLines, baseline: baseline, growthStop: stop)
    }

    /// `--round 2/3 --diff 190 --baseline 120@1 --growth-stop`. `--diff` and
    /// `--baseline` are left out when unknown, `--growth-stop` when it
    /// didn't fire.
    public var rendered: String {
        var parts = ["--round", "\(round)/\(budget)"]
        if let diffLines { parts += ["--diff", "\(diffLines)"] }
        if let baseline { parts += ["--baseline", baseline.token] }
        if growthStop { parts.append("--growth-stop") }
        return parts.joined(separator: " ")
    }
}

/// Who asked for a review round. Only automatic rounds count against the
/// budget's stop; the operator's own request always runs.
public enum ReviewKickoffOrigin: String, Sendable, Equatable {
    /// The auto-review watcher, for a review request in an `autoReviewRepos`
    /// repo.
    case requested
    /// The self-review kickoff, for the viewer's own PR in a `selfReviewRepos`
    /// repo (CROW-1767).
    case selfReview
    /// The operator: `crow start-review`, the Reviews board, or MCP
    /// `start_review`.
    case `operator`

    /// Whether Crow started the round by itself, so the budget can stop it.
    public var isAutomatic: Bool { self != .operator }
}

/// How many review rounds Crow starts on a PR by itself (crow#1816).
///
/// The budget is ``standardBudget`` rounds, or ``highRiskBudget`` when the PR
/// carries ``highRiskLabel`` (the review skill adds it in round 1 to a change
/// that touches security, auth, permissions, data loss or concurrency). Past
/// the budget Crow starts no further automatic or self-review round, labels
/// the PR ``needsHumanLabel`` and says so on the PR. Hitting the limit is
/// **not** approval: Crow never sets the `crow/review` status for it, so a
/// self-review's merge gate stays shut. A round the operator starts by hand
/// still runs.
public enum ReviewRoundBudget {
    public static let standardBudget = 3
    public static let highRiskBudget = 5
    /// Added by the review skill in round 1 to a risky change; raises the
    /// budget to ``highRiskBudget``.
    public static let highRiskLabel = "crow:high-risk"
    /// Added by Crow when the budget is spent, and by the review skill when it
    /// hands a decision to a person.
    public static let needsHumanLabel = "crow:needs-human"
    public static let needsHumanLabelColor = "D93F0B"
    public static let needsHumanLabelDescription =
        "A reviewer and the author disagree on a finding; a human decides"
    /// Marks Crow's "review budget spent" comment, so it can be found again.
    public static let spentCommentMarker = "<!-- crow:review-budget-spent -->"

    /// The budget for a PR with these label names. Matched case-insensitively,
    /// as GitHub matches label names.
    public static func budget(labels: [String]) -> Int {
        let risky = labels.contains { $0.caseInsensitiveCompare(highRiskLabel) == .orderedSame }
        return risky ? highRiskBudget : standardBudget
    }

    /// Whether Crow may start another round, and which one it would be.
    public enum Gate: Equatable, Sendable {
        /// Start round `round` of `budget`. Past the budget only for the
        /// operator, whose request always runs.
        case start(round: Int, budget: Int)
        /// An automatic round was asked for, and `started` rounds already used
        /// the `budget`. Start nothing.
        case spent(started: Int, budget: Int)
    }

    /// The decision for one kickoff. `started` is the rounds Crow has already
    /// started on the PR, and `labels` the PR's current label names.
    public static func gate(started: Int, labels: [String], origin: ReviewKickoffOrigin) -> Gate {
        let budget = budget(labels: labels)
        if origin.isAutomatic && started >= budget {
            return .spent(started: started, budget: budget)
        }
        return .start(round: started + 1, budget: budget)
    }

    /// Whether an automatic kickoff for this PR can be skipped before anything
    /// is fetched: the budget is spent and Crow has already said so for this
    /// budget. Without it the auto-review watcher would fetch the PR every
    /// poll only to stop again. A new label set (`crow:high-risk` added) makes
    /// the budget differ, and the kickoff goes through to decide again.
    public static func isHeld(ledger: ReviewRoundLedger?, labels: [String]) -> Bool {
        guard let ledger else { return false }
        let budget = budget(labels: labels)
        return ledger.started >= budget && ledger.spentNoticeBudget == budget
    }

    /// The comment Crow posts on a PR whose budget is spent. It is Crow's
    /// verdict on the loop, not on the code, and it says plainly that it is
    /// not an approval.
    public static func spentComment(prURL: String, started: Int, budget: Int) -> String {
        let rounds = started == 1 ? "1 review round" : "\(started) review rounds"
        return """
        ## Crow review: budget spent

        Crow has started \(rounds) on this pull request, and its budget is \(budget). It will not start another review by itself.

        **This is not an approval.** Crow has not set `crow/review` for this head, and has labeled the PR `\(needsHumanLabel)`: a person decides what happens next. Review it yourself, or start one more round by hand with `crow start-review --url \(prURL)`.

        A change that touches security, auth, permissions, data loss or concurrency gets a budget of \(highRiskBudget) when it carries `\(highRiskLabel)`.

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
