import Foundation

// MARK: - Cross-model review and review rounds (crow#1816)
//
// Mechanics live in crowd, judgment in the `crow-review-pr` skill. These are
// the mechanics' pure rules: which agent reviews a PR, which round this is, and
// when a review notes that the diff has grown.

/// The review rounds Crow has started on one PR (crow#1816), kept on its
/// `.pr` links (``SessionLink/reviewRounds``) so a `crowd` restart can't
/// reset the count, and in the store's per-PR map so the retention reaper
/// deleting every session that links the PR can't either.
public struct ReviewRoundLedger: Codable, Sendable, Equatable {
    /// Review rounds Crow has started on the PR, by any path: a requested
    /// review, a self-review, or the operator's `crow start-review`.
    public var started: Int
    /// The size the growth note measures from
    /// (``ReviewGrowth/isPastThreshold(lines:baseline:round:)``): the PR's
    /// diff size in the first round Crow could measure it (round 1, unless
    /// the PR's first rounds ran before Crow recorded sizes). Nil until then,
    /// and never moved after. A ledger from before crow#1937 may hold a later
    /// round's size, which it keeps.
    public var baseline: ReviewDiffBaseline?
    /// When Crow last wrote the ledger. The store's per-PR map drops a PR
    /// Crow hasn't touched for ``retention`` (``pruned(_:now:)``). Nil on a
    /// ledger written before Crow recorded it.
    public var updatedAt: Date?

    public init(started: Int, baseline: ReviewDiffBaseline? = nil, updatedAt: Date? = nil) {
        self.started = started
        self.baseline = baseline
        self.updatedAt = updatedAt
    }

    /// This ledger and `other` as one: the most rounds, and otherwise the
    /// copy Crow wrote last, filling in what it lacks from the other. Crow
    /// writes every copy together, so the copies only differ when one was
    /// lost, or sits on a link that was added or restored after the other
    /// was written. The newest copy wins the baseline: before crow#1937 a
    /// round could replace it, so an older copy may hold another one. A copy
    /// with no `updatedAt` counts as the older one.
    public func merging(_ other: ReviewRoundLedger) -> ReviewRoundLedger {
        let otherIsNewer = (other.updatedAt ?? .distantPast) > (updatedAt ?? .distantPast)
        let (newer, older) = otherIsNewer ? (other, self) : (self, other)
        return ReviewRoundLedger(
            started: max(started, other.started),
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

/// The growth note (crow#1816, crow#1937): a review of a PR whose diff has
/// grown well past its first measured size says so in one line. It is
/// information only and never affects the verdict.
public enum ReviewGrowth {
    /// The diff must have grown by more than this share of the baseline…
    public static let thresholdPercent = 25
    /// …and by at least this many changed lines, so a small PR gets no
    /// note for a few lines.
    public static let minimumLines = 40

    /// Whether a diff of `lines` in round `round` has grown past the threshold
    /// from `baseline`. Never in the round the baseline was measured in, so a
    /// first measured round gets no note.
    public static func isPastThreshold(lines: Int, baseline: ReviewDiffBaseline, round: Int) -> Bool {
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
    /// The PR's diff size now, or nil when GitHub didn't report it.
    public var diffLines: Int?
    /// The size the growth note measures from, or nil when Crow has none.
    public var baseline: ReviewDiffBaseline?
    /// Whether the diff has grown past the threshold since the baseline, so
    /// the review says so. It never affects the verdict (crow#1937).
    public var growthNote: Bool

    public init(round: Int, diffLines: Int?, baseline: ReviewDiffBaseline?, growthNote: Bool) {
        self.round = round
        self.diffLines = diffLines
        self.baseline = baseline
        self.growthNote = growthNote
    }

    /// The arguments for a round, from the PR's ledger before it starts and
    /// its diff size now. The first round Crow can measure is the baseline
    /// (see ``ReviewRoundLedger/baseline``), whoever starts it.
    public init(round: Int, diffLines: Int?, ledger: ReviewRoundLedger?) {
        let baseline = ledger?.baseline ?? diffLines.map { ReviewDiffBaseline(round: round, lines: $0) }
        let grown = diffLines.flatMap { lines in
            baseline.map { ReviewGrowth.isPastThreshold(lines: lines, baseline: $0, round: round) }
        } ?? false
        self.init(round: round, diffLines: diffLines, baseline: baseline, growthNote: grown)
    }

    /// `--round 2 --diff 190 --baseline 120@1 --growth-note`. `--diff` and
    /// `--baseline` are left out when unknown, `--growth-note` when the diff
    /// hasn't grown past the threshold.
    public var rendered: String {
        var parts = ["--round", "\(round)"]
        if let diffLines { parts += ["--diff", "\(diffLines)"] }
        if let baseline { parts += ["--baseline", baseline.token] }
        if growthNote { parts.append("--growth-note") }
        return parts.joined(separator: " ")
    }
}

/// Who asked for a review round. `crowd-automation.log` records it on each
/// `[ReviewKickoff] create` line; nothing else depends on it, and the
/// self-review gate (crow#1916) binds every origin alike.
public enum ReviewKickoffOrigin: String, Sendable, Equatable {
    /// The auto-review watcher, for a review request in an `autoReviewRepos`
    /// repo.
    case requested
    /// The self-review kickoff, for the viewer's own PR in a `selfReviewRepos`
    /// repo (CROW-1767).
    case selfReview
    /// An agent through the Crow MCP server's `start_review` tool.
    case mcp
    /// An agent in a work, review or job session, through `crow start-review`
    /// (crow#1916).
    case agent
    /// The operator: `crow start-review` from their own terminal or a Manager
    /// session, or the Reviews board.
    case `operator`

    /// Who a `start-review` request comes from, by the session that sent it.
    public static func forCaller(_ caller: UUID?, sessions: [Session]) -> ReviewKickoffOrigin {
        SessionLineage.isAgentSession(caller, sessions: sessions) ? .agent : .operator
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
