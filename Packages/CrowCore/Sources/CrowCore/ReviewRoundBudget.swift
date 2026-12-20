import Foundation

// MARK: - Cross-model review and the review round budget (crow#1816)
//
// Mechanics live in crowd, judgment in the `crow-review-pr` skill. These are
// the mechanics' pure rules: which agent reviews a PR, how many review rounds
// Crow may start on it by itself, and what Crow says when it stops.

/// The review rounds Crow has started on one PR (crow#1816), kept on its
/// `.pr` links (``SessionLink/reviewRounds``) so a `crowd` restart can't
/// reset the count.
public struct ReviewRoundLedger: Codable, Sendable, Equatable {
    /// Review rounds Crow has started on the PR, by any path: a requested
    /// review, a self-review, or the operator's `crow start-review`.
    public var started: Int
    /// The budget in force when Crow last said the budget was spent (the
    /// `crow:needs-human` label and the "review budget spent" comment). Nil
    /// until then. A different budget, from `crow:high-risk` coming or going,
    /// makes the notice due again.
    public var spentNoticeBudget: Int?

    public init(started: Int, spentNoticeBudget: Int? = nil) {
        self.started = started
        self.spentNoticeBudget = spentNoticeBudget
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

    /// The text of the `--round` argument a review is started with, `N/M`.
    public static func roundArgument(round: Int, budget: Int) -> String {
        "\(round)/\(budget)"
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
