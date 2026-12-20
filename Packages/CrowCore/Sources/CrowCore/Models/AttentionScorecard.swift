import Foundation

/// The Scorecard's **Attention** block (crow#1812): how often merged work
/// needed the operator, week by week, against the operator's own trailing
/// 4-week median (ADR 0008's private self-comparison; nothing here names or
/// ranks people).
///
/// The unit is a **merged session PR**: a PR Crow saw merge whose
/// `Crow-Session:` trailers name at least one measured session (an SDK
/// session whose kickoff Crow saw, so it saw every input after it). Each is
/// bucketed by the ISO week Crow saw it merge, as `ScorecardModel` buckets.
///
/// - `merged`: those PRs. A merged PR whose sessions aren't measured (a
///   terminal session, one from before the record, a Manager) counts in
///   `not_measured` instead.
/// - `merged_untouched` / `untouched_share`: the PRs whose sessions got no
///   touch after the kickoff.
/// - `touches_per_merged_pr_median` / `_mean`: a PR's touches are its
///   measured sessions' touches added up. A session behind two merged PRs
///   counts its touches for each.
/// - `needs_you_wait_p50_s` / `_p90_s`: over every resolved ask of those
///   sessions, in seconds. Nil for a week with no asks.
///
/// A week with no merges has `no_merges: true` and null rates, not zeros:
/// absence isn't a zero, as on the rest of the Scorecard.
public struct AttentionScorecard: Codable, Sendable, Equatable {
    public struct Week: Codable, Sendable, Equatable {
        /// The week's Monday, `yyyy-MM-dd` in the scorecard's time zone.
        public var weekStart: String
        public var weekStartMillis: Double
        public var merged: Int
        public var mergedUntouched: Int
        public var notMeasured: Int
        public var untouchedShare: Double?
        public var touchesPerMergedPRMedian: Double?
        public var touchesPerMergedPRMean: Double?
        /// Resolved asks behind the wait percentiles.
        public var asks: Int
        public var needsYouWaitP50Seconds: Double?
        public var needsYouWaitP90Seconds: Double?
        public var noMerges: Bool

        public init(
            weekStart: String, weekStartMillis: Double, merged: Int, mergedUntouched: Int, notMeasured: Int,
            untouchedShare: Double?, touchesPerMergedPRMedian: Double?, touchesPerMergedPRMean: Double?,
            asks: Int, needsYouWaitP50Seconds: Double?, needsYouWaitP90Seconds: Double?
        ) {
            self.weekStart = weekStart
            self.weekStartMillis = weekStartMillis
            self.merged = merged
            self.mergedUntouched = mergedUntouched
            self.notMeasured = notMeasured
            self.untouchedShare = untouchedShare
            self.touchesPerMergedPRMedian = touchesPerMergedPRMedian
            self.touchesPerMergedPRMean = touchesPerMergedPRMean
            self.asks = asks
            self.needsYouWaitP50Seconds = needsYouWaitP50Seconds
            self.needsYouWaitP90Seconds = needsYouWaitP90Seconds
            self.noMerges = merged == 0
        }

        enum CodingKeys: String, CodingKey {
            case weekStart = "week_start"
            case weekStartMillis = "week_start_millis"
            case merged
            case mergedUntouched = "merged_untouched"
            case notMeasured = "not_measured"
            case untouchedShare = "untouched_share"
            case touchesPerMergedPRMedian = "touches_per_merged_pr_median"
            case touchesPerMergedPRMean = "touches_per_merged_pr_mean"
            case asks
            case needsYouWaitP50Seconds = "needs_you_wait_p50_s"
            case needsYouWaitP90Seconds = "needs_you_wait_p90_s"
            case noMerges = "no_merges"
        }

        /// Nulls are written out, so every row has every key.
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(weekStart, forKey: .weekStart)
            try c.encode(weekStartMillis, forKey: .weekStartMillis)
            try c.encode(merged, forKey: .merged)
            try c.encode(mergedUntouched, forKey: .mergedUntouched)
            try c.encode(notMeasured, forKey: .notMeasured)
            try c.encode(untouchedShare, forKey: .untouchedShare)
            try c.encode(touchesPerMergedPRMedian, forKey: .touchesPerMergedPRMedian)
            try c.encode(touchesPerMergedPRMean, forKey: .touchesPerMergedPRMean)
            try c.encode(asks, forKey: .asks)
            try c.encode(needsYouWaitP50Seconds, forKey: .needsYouWaitP50Seconds)
            try c.encode(needsYouWaitP90Seconds, forKey: .needsYouWaitP90Seconds)
            try c.encode(noMerges, forKey: .noMerges)
        }
    }

    /// Medians over the trailing weeks (before this one) that had merges;
    /// the wait medians over those that also had asks. Nil without them.
    public struct Baseline: Codable, Sendable, Equatable {
        public var weeksAvailable: Int
        public var untouchedShare: Double?
        public var touchesPerMergedPRMedian: Double?
        public var touchesPerMergedPRMean: Double?
        public var needsYouWaitP50Seconds: Double?
        public var needsYouWaitP90Seconds: Double?

        public init(
            weeksAvailable: Int, untouchedShare: Double?, touchesPerMergedPRMedian: Double?,
            touchesPerMergedPRMean: Double?, needsYouWaitP50Seconds: Double?, needsYouWaitP90Seconds: Double?
        ) {
            self.weeksAvailable = weeksAvailable
            self.untouchedShare = untouchedShare
            self.touchesPerMergedPRMedian = touchesPerMergedPRMedian
            self.touchesPerMergedPRMean = touchesPerMergedPRMean
            self.needsYouWaitP50Seconds = needsYouWaitP50Seconds
            self.needsYouWaitP90Seconds = needsYouWaitP90Seconds
        }

        enum CodingKeys: String, CodingKey {
            case weeksAvailable = "weeks_available"
            case untouchedShare = "untouched_share"
            case touchesPerMergedPRMedian = "touches_per_merged_pr_median"
            case touchesPerMergedPRMean = "touches_per_merged_pr_mean"
            case needsYouWaitP50Seconds = "needs_you_wait_p50_s"
            case needsYouWaitP90Seconds = "needs_you_wait_p90_s"
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(weeksAvailable, forKey: .weeksAvailable)
            try c.encode(untouchedShare, forKey: .untouchedShare)
            try c.encode(touchesPerMergedPRMedian, forKey: .touchesPerMergedPRMedian)
            try c.encode(touchesPerMergedPRMean, forKey: .touchesPerMergedPRMean)
            try c.encode(needsYouWaitP50Seconds, forKey: .needsYouWaitP50Seconds)
            try c.encode(needsYouWaitP90Seconds, forKey: .needsYouWaitP90Seconds)
        }
    }

    /// The trailing weeks and this one, oldest first: the last row is this week.
    public var weeks: [Week]
    public var baseline: Baseline
    /// What the measure can't see.
    public var coverage: String

    public static let coverageNote =
        "SDK sessions only: on a terminal session the operator types straight into its terminal, which Crow "
        + "can't count. A merged PR whose sessions Crow didn't see from their kickoff (a terminal session, or one "
        + "started before Crow kept this record) is not measured."

    enum CodingKeys: String, CodingKey {
        case weeks, baseline, coverage
    }

    public init(weeks: [Week], baseline: Baseline, coverage: String = AttentionScorecard.coverageNote) {
        self.weeks = weeks
        self.baseline = baseline
        self.coverage = coverage
    }

    /// The row for this week (the last one).
    public var currentWeek: Week? { weeks.last }

    // MARK: - Build

    /// One merged session PR's numbers.
    struct Sample: Equatable {
        var touches: Int
        var waits: [Double]
    }

    /// The block at `now`: this week and the trailing
    /// ``EfficiencyGrading/Tuning/baselineWeekCount`` weeks, from the PRs
    /// Crow saw merge. A session's record is its live one when the session is
    /// still in `sessions`, else its last snapshot.
    public static func build(
        attributions: [PRSessionAttribution],
        snapshots: [SessionAttentionSnapshot],
        sessions: [Session],
        now: Date,
        calendar: Calendar
    ) -> AttentionScorecard {
        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = calendar.timeZone
        let current = iso.dateInterval(of: .weekOfYear, for: now) ?? DateInterval(start: now, duration: 7 * 86_400)
        let trailing = EfficiencyGrading.Tuning.baselineWeekCount
        var intervals: [DateInterval] = []
        for offset in stride(from: trailing, through: 1, by: -1) {
            guard let date = iso.date(byAdding: .weekOfYear, value: -offset, to: current.start),
                  let interval = iso.dateInterval(of: .weekOfYear, for: date) else { continue }
            intervals.append(interval)
        }
        intervals.append(current)

        var records: [UUID: SessionAttentionSnapshot] = [:]
        for snapshot in snapshots { records[snapshot.sessionID] = snapshot }
        for session in sessions {
            if let live = SessionAttentionSnapshot(session, at: now) { records[session.id] = live }
            else { records.removeValue(forKey: session.id) }
        }

        var samples = Array(repeating: [Sample](), count: intervals.count)
        var notMeasured = Array(repeating: 0, count: intervals.count)
        for attribution in attributions {
            guard attribution.state == "MERGED", let mergedAt = attribution.mergedAt,
                  let index = intervals.firstIndex(where: { mergedAt >= $0.start && mergedAt < $0.end }) else { continue }
            let measured = attribution.sessionIDs.compactMap { records[$0] }.filter(isMeasured)
            guard !measured.isEmpty else {
                notMeasured[index] += 1
                continue
            }
            samples[index].append(Sample(
                touches: measured.reduce(0) { $0 + $1.attention.touches },
                waits: measured.flatMap(\.attention.waits)))
        }

        let dayFormatter = DateFormatter()
        dayFormatter.calendar = iso
        dayFormatter.timeZone = iso.timeZone
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.dateFormat = "yyyy-MM-dd"
        let weeks = intervals.indices.map { i in
            week(start: intervals[i].start, samples: samples[i], notMeasured: notMeasured[i], formatter: dayFormatter)
        }
        return AttentionScorecard(weeks: weeks, baseline: baseline(from: Array(weeks.dropLast())))
    }

    /// A session's record counts when it is an SDK session (not a Manager)
    /// whose kickoff Crow saw.
    static func isMeasured(_ record: SessionAttentionSnapshot) -> Bool {
        record.kind != .manager && record.agentRuntime == .sdk && record.attention.isMeasured
    }

    static func week(start: Date, samples: [Sample], notMeasured: Int, formatter: DateFormatter) -> Week {
        let touches = samples.map { Double($0.touches) }
        let waits = samples.flatMap(\.waits)
        let untouched = samples.filter { $0.touches == 0 }.count
        return Week(
            weekStart: formatter.string(from: start),
            weekStartMillis: (start.timeIntervalSince1970 * 1000).rounded(),
            merged: samples.count,
            mergedUntouched: untouched,
            notMeasured: notMeasured,
            untouchedShare: samples.isEmpty ? nil : Double(untouched) / Double(samples.count),
            touchesPerMergedPRMedian: percentile(touches, 0.5),
            touchesPerMergedPRMean: touches.isEmpty ? nil : touches.reduce(0, +) / Double(touches.count),
            asks: waits.count,
            needsYouWaitP50Seconds: percentile(waits, 0.5),
            needsYouWaitP90Seconds: percentile(waits, 0.9))
    }

    static func baseline(from prior: [Week]) -> Baseline {
        let merged = prior.filter { !$0.noMerges }
        func median(_ values: [Double?]) -> Double? { percentile(values.compactMap { $0 }, 0.5) }
        return Baseline(
            weeksAvailable: merged.count,
            untouchedShare: median(merged.map(\.untouchedShare)),
            touchesPerMergedPRMedian: median(merged.map(\.touchesPerMergedPRMedian)),
            touchesPerMergedPRMean: median(merged.map(\.touchesPerMergedPRMean)),
            needsYouWaitP50Seconds: median(merged.map(\.needsYouWaitP50Seconds)),
            needsYouWaitP90Seconds: median(merged.map(\.needsYouWaitP90Seconds)))
    }

    /// The `p` quantile (0…1) by linear interpolation between closest ranks,
    /// so the 0.5 quantile is the standard median. Nil for no values.
    static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let rank = min(max(p, 0), 1) * Double(sorted.count - 1)
        let lower = Int(rank.rounded(.down))
        let upper = Int(rank.rounded(.up))
        let fraction = rank - Double(lower)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * fraction
    }
}
