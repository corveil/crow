import Foundation

/// The Scorecard's **Review loops** list (crow#1912): every PR Crow has
/// counted rounds or turns for, the ones that took the most review rounds
/// first, with a summary.
///
/// Built from what Crow keeps per PR (``PRRoundHistory``, ``ReviewRoundLedger``
/// and ``PRSessionAttribution``), so a PR stays listed after its sessions are
/// deleted. A count or state Crow has no record of is null, never 0. Feeds no
/// grade.
public struct ReviewHistory: Codable, Sendable, Equatable {
    /// A PR's state as Crow last saw it.
    public enum State: String, Codable, Sendable {
        case open, merged, closed
    }

    public struct Row: Codable, Sendable, Equatable {
        public var prURL: String
        /// `owner/repo`, and the PR's number: null when the URL gives neither.
        public var repo: String?
        public var number: Int?
        public var reviewRounds: Int?
        public var fixRounds: Int?
        public var reviewTurns: Int?
        public var workTurns: Int?
        public var state: State?
        /// When Crow first saw the PR merged, in epoch milliseconds like the
        /// rest of the Scorecard.
        public var mergedAtMillis: Double?

        enum CodingKeys: String, CodingKey {
            case prURL = "pr_url"
            case repo, number
            case reviewRounds = "review_rounds"
            case fixRounds = "fix_rounds"
            case reviewTurns = "review_turns"
            case workTurns = "work_turns"
            case state
            case mergedAtMillis = "merged_at_millis"
        }

        /// Nulls are written out, so every row has every key.
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(prURL, forKey: .prURL)
            try c.encode(repo, forKey: .repo)
            try c.encode(number, forKey: .number)
            try c.encode(reviewRounds, forKey: .reviewRounds)
            try c.encode(fixRounds, forKey: .fixRounds)
            try c.encode(reviewTurns, forKey: .reviewTurns)
            try c.encode(workTurns, forKey: .workTurns)
            try c.encode(state, forKey: .state)
            try c.encode(mergedAtMillis, forKey: .mergedAtMillis)
        }
    }

    public struct Summary: Codable, Sendable, Equatable {
        /// PRs with a recorded review round count: the ones the rest of the
        /// summary is over.
        public var reviewedPRs: Int
        /// Null when no PR has a recorded count.
        public var medianReviewRounds: Double?
        /// Of those, the PRs that took ``longLoopRounds`` or more.
        public var longLoopPRs: Int
        public var longLoopRounds: Int

        enum CodingKeys: String, CodingKey {
            case reviewedPRs = "reviewed_prs"
            case medianReviewRounds = "median_review_rounds"
            case longLoopPRs = "long_loop_prs"
            case longLoopRounds = "long_loop_rounds"
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(reviewedPRs, forKey: .reviewedPRs)
            try c.encode(medianReviewRounds, forKey: .medianReviewRounds)
            try c.encode(longLoopPRs, forKey: .longLoopPRs)
            try c.encode(longLoopRounds, forKey: .longLoopRounds)
        }
    }

    /// Review rounds from which a PR counts as a long loop.
    public static let longLoopRounds = 4

    public var summary: Summary
    public var prs: [Row]

    /// All maps are keyed by PR URL. `live` is the status of PRs that a
    /// session still links.
    public init(
        history: [String: PRRoundHistory],
        ledgers: [String: ReviewRoundLedger],
        attributions: [String: PRSessionAttribution],
        live: [String: PRStatus] = [:]
    ) {
        let rows = Set(history.keys).union(ledgers.keys).compactMap { url -> Row? in
            guard let counts = PRRoundSummary(history: history[url], ledger: ledgers[url]) else { return nil }
            let attribution = attributions[url]
            let parsed = Session.parseReviewPR(url: url)
            return Row(
                prURL: url,
                repo: attribution?.repoNameWithOwner ?? parsed.map { "\($0.owner)/\($0.repo)" },
                number: attribution?.prNumber ?? parsed?.number,
                reviewRounds: counts.reviewRounds, fixRounds: counts.fixRounds,
                reviewTurns: counts.reviewTurns, workTurns: counts.workTurns,
                state: Self.state(attribution: attribution, live: live[url]),
                mergedAtMillis: attribution?.mergedAt.map { $0.timeIntervalSince1970 * 1000 })
        }
        prs = rows.sorted(by: Self.precedes)
        let rounds = rows.compactMap(\.reviewRounds)
        summary = Summary(
            reviewedPRs: rounds.count,
            medianReviewRounds: AttentionScorecard.percentile(rounds.map(Double.init), 0.5),
            longLoopPRs: rounds.count { $0 >= Self.longLoopRounds },
            longLoopRounds: Self.longLoopRounds)
    }

    /// Most review rounds first, then most fix rounds, an unknown count after
    /// every known one. Ties go by repo, newest PR first, so the order is
    /// stable.
    static func precedes(_ a: Row, _ b: Row) -> Bool {
        let (aRounds, bRounds) = (a.reviewRounds ?? -1, b.reviewRounds ?? -1)
        if aRounds != bRounds { return aRounds > bRounds }
        let (aFixes, bFixes) = (a.fixRounds ?? -1, b.fixRounds ?? -1)
        if aFixes != bFixes { return aFixes > bFixes }
        if a.repo != b.repo { return (a.repo ?? "") < (b.repo ?? "") }
        if a.number != b.number { return (a.number ?? 0) > (b.number ?? 0) }
        return a.prURL < b.prURL
    }

    /// A finished state wins, whichever source saw it: the stored record can
    /// lag the live status, and stops at "open" for a PR Crow stopped polling.
    static func state(attribution: PRSessionAttribution?, live: PRStatus?) -> State? {
        if live?.isMerged == true { return .merged }
        if let live, !live.isOpen { return .closed }
        if let stored = attribution.flatMap({ State(rawValue: $0.state.lowercased()) }) { return stored }
        return live == nil ? nil : .open
    }
}
