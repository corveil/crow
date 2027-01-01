import Foundation

/// What each merge costs in a repo, counted per UTC day (crow#1982,
/// `docs/merge-numbers.md`): full CI suites per merged PR, suites nobody asked
/// for on held PRs, branch updates per merge, and the time from Ship to merge,
/// beside how long PRs waited for a person. The unit is the repo, never a
/// person (ADR 0008).
///
/// Pure: GitHub's workflow runs and PR timelines in, daily counts and alerts
/// out. `MergeNumbersService` in CrowEngine reads GitHub and keeps the days.
/// Days are UTC so that a day here is the day `gh run list --created` filters.
public enum MergeNumbers {
    /// Days the Scorecard shows, and the longest a day is kept.
    public static let dayCount = 30

    // MARK: Facts

    /// One Actions run a pull request started.
    public struct Run: Sendable, Equatable {
        public var id: Int
        /// The workflow's file, `.github/workflows/test.yml`.
        public var workflow: String
        public var branch: String
        public var sha: String
        public var createdAt: Date
        public var fromFork: Bool

        public init(id: Int, workflow: String, branch: String, sha: String, createdAt: Date, fromFork: Bool = false) {
            self.id = id
            self.workflow = workflow
            self.branch = branch
            self.sha = sha
            self.createdAt = createdAt
            self.fromFork = fromFork
        }
    }

    public struct LabelEvent: Sendable, Equatable {
        public var at: Date
        public var name: String
        public var added: Bool

        public init(at: Date, name: String, added: Bool) {
            self.at = at
            self.name = name
            self.added = added
        }

        var isFullSuite: Bool { isNamed(CIGateConvention.fullSuiteLabel) }

        func isNamed(_ other: String) -> Bool { name.caseInsensitiveCompare(other) == .orderedSame }
    }

    /// A PR turned into a draft, or marked ready.
    public struct DraftEvent: Sendable, Equatable {
        public var at: Date
        public var draft: Bool

        public init(at: Date, draft: Bool) {
            self.at = at
            self.draft = draft
        }
    }

    /// A commit that was once the PR's head.
    public struct Push: Sendable, Equatable {
        public var at: Date
        /// It only brought the branch up to date with its base.
        public var isBranchUpdate: Bool

        public init(at: Date, isBranchUpdate: Bool) {
            self.at = at
            self.isBranchUpdate = isBranchUpdate
        }
    }

    public struct PR: Sendable, Equatable {
        public var number: Int
        public var branch: String
        public var fromFork: Bool
        public var createdAt: Date
        public var mergedAt: Date?
        public var closedAt: Date?
        /// Oldest first.
        public var labelEvents: [LabelEvent]
        /// By commit id.
        public var pushes: [String: Push]
        public var approvals: [Date]
        /// Oldest first.
        public var draftEvents: [DraftEvent]

        public init(
            number: Int, branch: String, fromFork: Bool = false, createdAt: Date, mergedAt: Date? = nil,
            closedAt: Date? = nil, labelEvents: [LabelEvent] = [], pushes: [String: Push] = [:], approvals: [Date] = [],
            draftEvents: [DraftEvent] = []
        ) {
            self.number = number
            self.branch = branch
            self.fromFork = fromFork
            self.createdAt = createdAt
            self.mergedAt = mergedAt
            self.closedAt = closedAt
            self.labelEvents = labelEvents.sorted { $0.at < $1.at }
            self.pushes = pushes
            self.approvals = approvals
            self.draftEvents = draftEvents.sorted { $0.at < $1.at }
        }

        public var usesFullSuiteLabel: Bool { labelEvents.contains(where: \.isFullSuite) }

        /// Whether the label was on at `date`. GitHub hands out a timeline's
        /// newest events, so before the first one we have, the label was in
        /// the opposite state.
        func hadLabel(_ name: String, at date: Date) -> Bool {
            let events = labelEvents.filter { $0.isNamed(name) }
            if let last = events.last(where: { $0.at <= date }) { return last.added }
            return events.first.map { !$0.added } ?? false
        }

        /// Whether it was a draft at `date`, read back the same way.
        func wasDraft(at date: Date) -> Bool {
            if let last = draftEvents.last(where: { $0.at <= date }) { return last.draft }
            return draftEvents.first.map { !$0.draft } ?? false
        }

        /// The time from first approval to merge, split by who it waited for,
        /// in minutes. Crow can merge a PR only while it is on Ship and not a
        /// draft, so its clock runs then and stops otherwise: the rest is time
        /// a person took to choose Ship or to mark the PR ready.
        ///
        /// Ship is `crow:merge` on the PR, or a stretch crowd noted in
        /// `shipped`: the label stays off a Ship PR that has `ci:full`.
        ///
        /// Nil without an approval before the merge. `crow` is nil for a PR a
        /// person merged without ever choosing Ship, as with **Merge PR**.
        func waits(shipped: [SettingSpan]) -> (crow: Double?, person: Double)? {
            guard let merged = mergedAt, let approved = approvals.min(), approved <= merged else { return nil }
            let shipped = shipped.filter { $0.pr == number }
            func onShip(at date: Date) -> Bool {
                hadLabel(MergeNumbers.shipLabel, at: date)
                    || shipped.contains { $0.from <= date && ($0.to ?? .distantFuture) > date }
            }
            var marks = labelEvents.filter { $0.isNamed(MergeNumbers.shipLabel) }.map(\.at)
            marks += draftEvents.map(\.at) + shipped.map(\.from) + shipped.compactMap(\.to)
            marks = [approved] + marks.filter { $0 > approved && $0 < merged }.sorted() + [merged]
            var crow: TimeInterval = 0
            var person: TimeInterval = 0
            var everShipped = false
            for (from, to) in zip(marks, marks.dropFirst()) {
                let ship = onShip(at: from)
                everShipped = everShipped || ship
                if ship, !wasDraft(at: from) {
                    crow += to.timeIntervalSince(from)
                } else {
                    person += to.timeIntervalSince(from)
                }
            }
            func minutes(_ seconds: TimeInterval) -> Double { (seconds / 6).rounded() / 10 }
            return (everShipped ? minutes(crow) : nil, minutes(person))
        }

        func isOpen(at date: Date) -> Bool {
            // Webhooks lag: a run can be stamped just after its PR closed.
            date >= createdAt.addingTimeInterval(-60)
                && date <= (mergedAt ?? closedAt ?? .distantFuture).addingTimeInterval(60)
        }
    }

    /// Whether a commit subject is a merge from another branch into this one,
    /// as `git merge`, GitHub's Update branch and agents write it.
    public static func isMergeSubject(_ subject: String) -> Bool {
        subject.range(
            of: #"^Merge (remote-tracking branch|branch|commit|(origin|upstream)/|(main|master|develop)\b)"#,
            options: .regularExpression) != nil
    }

    /// Whether a force-push only moved the same work onto a newer base: its
    /// newest commit keeps its author date, subject and size. A rebase that
    /// also changed the work, or resolved a conflict in that commit, doesn't.
    public static func isRebase(
        before: (authored: String, subject: String, additions: Int, deletions: Int),
        after: (authored: String, subject: String, additions: Int, deletions: Int)
    ) -> Bool {
        before == after
    }

    // MARK: Merge settings

    /// The label that mirrors Ship on a PR (crow#1977).
    static let shipLabel = "crow:merge"

    /// A stretch in which a PR was set to Hold, so nobody wanted its suites
    /// run again, or to Ship. GitHub doesn't know the first and only mostly
    /// knows the second, so crowd notes both as they happen.
    public struct SettingSpan: Codable, Sendable, Equatable {
        public var pr: Int
        public var from: Date
        public var to: Date?

        public init(pr: Int, from: Date, to: Date? = nil) {
            self.pr = pr
            self.from = from
            self.to = to
        }
    }

    // MARK: Days

    public struct UnaskedSuite: Codable, Sendable, Equatable {
        public var pr: Int
        public var at: Date
        /// `branch update`, or the label's name.
        public var cause: String

        public init(pr: Int, at: Date, cause: String) {
            self.pr = pr
            self.at = at
            self.cause = cause
        }
    }

    public struct Day: Codable, Sendable, Equatable {
        /// `yyyy-MM-dd`, UTC.
        public var day: String
        public var suites: Int
        public var merged: Int
        public var branchUpdates: Int
        /// Minutes each PR merged this day was approved, on Ship and not a
        /// draft: what Crow, CI and the agents took. None for a PR a person
        /// merged without choosing Ship.
        public var waits: [Double]
        /// Minutes each approved PR merged this day waited for a person, 0 for
        /// one that needed nobody. Nil on a day counted before crowd told the
        /// two apart: its `waits` then hold both together.
        public var personWaits: [Double]?
        /// Nil for a day with no held PR, or before crowd began noting them.
        public var unasked: [UnaskedSuite]?
        /// Runs of the gated workflow whose PR wasn't found, so whether they
        /// were full suites isn't known. In no other number.
        public var unmatchedRuns: Int
        /// Read after the day ended, so it won't change.
        public var complete: Bool

        public init(
            day: String, suites: Int = 0, merged: Int = 0, branchUpdates: Int = 0, waits: [Double] = [],
            personWaits: [Double]? = [], unasked: [UnaskedSuite]? = [], unmatchedRuns: Int = 0, complete: Bool = true
        ) {
            self.day = day
            self.suites = suites
            self.merged = merged
            self.branchUpdates = branchUpdates
            self.waits = waits
            self.personWaits = personWaits
            self.unasked = unasked
            self.unmatchedRuns = unmatchedRuns
            self.complete = complete
        }

        /// Whether who its PRs waited for is known. Not on a day counted
        /// before the split, unless nothing merged.
        public var hasSplitWaits: Bool { personWaits != nil || merged == 0 }
    }

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()

    public static func day(of date: Date) -> String {
        let c = utc.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// The moment a day starts; nil for anything but `yyyy-MM-dd`.
    public static func start(ofDay day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return utc.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// The `count` days up to and including `date`'s, oldest first.
    public static func days(endingAt date: Date, count: Int = dayCount) -> [String] {
        let today = utc.startOfDay(for: date)
        return (0..<count).reversed().map { day(of: today.addingTimeInterval(TimeInterval(-86_400 * $0))) }
    }

    // MARK: Counting

    enum Cause: Equatable {
        case content, branchUpdate, fullSuiteLabel, otherLabel(String), unknown

        /// Why nobody asked for a suite this started on a held PR; nil when
        /// somebody did, or nobody can say.
        var unasked: String? {
            switch self {
            case .branchUpdate: "branch update"
            case .otherLabel(let name): name
            case .content, .fullSuiteLabel, .unknown: nil
            }
        }
    }

    /// What started a run. `seen` is whether this commit already had a run of
    /// the workflow, so a push can't be the cause.
    static func cause(of run: Run, on pr: PR, seen: Bool) -> Cause {
        let label = pr.labelEvents.last {
            $0.at <= run.createdAt.addingTimeInterval(2) && $0.at >= run.createdAt.addingTimeInterval(-20)
        }
        let push = pr.pushes[run.sha]
        // The first run we know of on a commit is its push's, unless the
        // commit is old news and a label changed that second.
        let stale = push.map { $0.at < run.createdAt.addingTimeInterval(-600) } ?? false
        if !seen, !(stale && label != nil) {
            return push?.isBranchUpdate == true ? .branchUpdate : .content
        }
        guard let label else { return .unknown }
        return label.isFullSuite ? .fullSuiteLabel : .otherLabel(label.name)
    }

    /// Counts `days`. `prs` must hold every PR updated since the first of them.
    ///
    /// - Parameter labelGated: the repo runs its suite only while a PR carries
    ///   `ci:full` (``CIGateConvention``), and `runs` holds only that
    ///   workflow's. Elsewhere every workflow one event starts is one suite.
    public static func count(
        runs: [Run], prs: [PR], labelGated: Bool, held: [SettingSpan], shipped: [SettingSpan] = [],
        heldSince: Date?, days: [String], now: Date
    ) -> [Day] {
        var result: [String: Day] = [:]
        for day in days {
            guard let start = start(ofDay: day) else { continue }
            let end = start.addingTimeInterval(86_400)
            let anyHeld = heldSince.map { $0 < end } ?? false
                && held.contains { $0.from < end && ($0.to ?? .distantFuture) >= start }
            result[day] = Day(
                day: day, unasked: anyHeld ? [] : nil, complete: now >= end.addingTimeInterval(600))
        }

        let byBranch = Dictionary(grouping: prs) { "\($0.fromFork) \($0.branch)" }
        var seen = Set<String>()
        // The suite being put together per commit: when it began, and its
        // workflows so far.
        var open: [String: (at: Date, workflows: Set<String>)] = [:]
        for run in runs.sorted(by: { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }) {
            let commit = "\(run.fromFork) \(run.branch) \(run.sha)"
            if let suite = open[commit], !suite.workflows.contains(run.workflow),
               run.createdAt.timeIntervalSince(suite.at) <= 60 {
                open[commit]?.workflows.insert(run.workflow)
                continue
            }
            open[commit] = (run.createdAt, [run.workflow])
            let first = seen.insert(commit).inserted
            let day = day(of: run.createdAt)
            guard result[day] != nil else { continue }
            let pr = byBranch["\(run.fromFork) \(run.branch)"]?.last { $0.isOpen(at: run.createdAt) }
            if labelGated {
                guard let pr else {
                    result[day]?.unmatchedRuns += 1
                    continue
                }
                guard pr.hadLabel(CIGateConvention.fullSuiteLabel, at: run.createdAt) else { continue }
            }
            result[day]?.suites += 1
            guard let pr, let why = cause(of: run, on: pr, seen: !first).unasked,
                  held.contains(where: {
                      $0.pr == pr.number && $0.from <= run.createdAt && ($0.to ?? .distantFuture) >= run.createdAt
                  }) else { continue }
            result[day]?.unasked?.append(UnaskedSuite(pr: pr.number, at: run.createdAt, cause: why))
        }

        for pr in prs {
            for push in pr.pushes.values where push.isBranchUpdate && pr.isOpen(at: push.at) {
                result[day(of: push.at)]?.branchUpdates += 1
            }
            guard let merged = pr.mergedAt else { continue }
            let day = day(of: merged)
            result[day]?.merged += 1
            if let waits = pr.waits(shipped: shipped) {
                if let crow = waits.crow { result[day]?.waits.append(crow) }
                result[day]?.personWaits?.append(waits.person)
            }
        }
        return days.compactMap { result[$0] }
    }

    // MARK: Numbers

    public enum Metric: String, Codable, Sendable, CaseIterable {
        case suites = "suites_per_merged_pr"
        case unasked = "unasked_suites"
        case branchUpdates = "branch_updates_per_merge"
        /// Crow's part of the wait from approval to merge: the PR was on Ship.
        case wait = "ship_to_merge_minutes"
        /// A person's part of it, over the PRs that had one.
        case personWait = "person_wait_minutes"

        /// At most this. The first two are the epic's (crow#1970): 1.5 suites
        /// a merge, none on a held PR nobody asked for. The next two are set
        /// here: one update brings a PR that is next in line up to date, and a
        /// PR approved with nothing ahead of it waits for one suite. How long
        /// a person takes to choose Ship is theirs, so that has no target and
        /// never alerts.
        public var target: Double? {
            switch self {
            case .suites: 1.5
            case .unasked: 0
            case .branchUpdates: 1
            case .wait: 30
            case .personWait: nil
            }
        }

        /// The smallest rise over the repo's normal worth an alert, so that a
        /// small normal doesn't make small changes look large.
        var smallestRise: Double {
            switch self {
            case .suites, .branchUpdates: 0.5
            case .wait, .personWait: 15
            case .unasked: 1
            }
        }
    }

    /// One number over some days. Nil when those days can't give it: no merge,
    /// none that was approved and on Ship, none that waited for a person, or a
    /// wait that was counted before it was split.
    /// Never 0 for "nothing to count".
    public static func value(_ metric: Metric, over days: [Day]) -> Double? {
        let merged = Double(days.reduce(0) { $0 + $1.merged })
        if metric == .wait || metric == .personWait, !days.allSatisfy(\.hasSplitWaits) { return nil }
        switch metric {
        case .suites: return merged > 0 ? Double(days.reduce(0) { $0 + $1.suites }) / merged : nil
        case .branchUpdates: return merged > 0 ? Double(days.reduce(0) { $0 + $1.branchUpdates }) / merged : nil
        case .wait: return median(days.flatMap(\.waits))
        case .personWait: return median(days.flatMap { $0.personWaits ?? [] }.filter { $0 > 0 })
        case .unasked:
            let known = days.compactMap(\.unasked)
            return known.isEmpty ? nil : Double(known.reduce(0) { $0 + $1.count })
        }
    }

    /// PRs merged in these days that waited for a person after their approval.
    /// Nil when any of the days can't say, so a part never reads as the whole.
    public static func neededPerson(over days: [Day]) -> Int? {
        guard days.allSatisfy(\.hasSplitWaits) else { return nil }
        return days.reduce(0) { $0 + ($1.personWaits ?? []).count { $0 > 0 } }
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    /// Fewest merges that make up "recently", and how far back to look.
    static let recentMerges = 5
    static let recentDays = 7
    /// What a normal needs: days that had merges, and merges in all.
    static let normalDays = 5
    static let normalMerges = 15
    static let normalWindow = 14

    /// The newest days that hold at least five merges between them, oldest
    /// first; nil when the last seven don't. A quiet night keeps yesterday in
    /// view, so an alert doesn't clear and come back each day.
    public static func recent(_ days: [Day], now: Date) -> [Day]? {
        let window = Set(self.days(endingAt: now, count: recentDays))
        var picked: [Day] = []
        for day in days.sorted(by: { $0.day > $1.day }) where window.contains(day.day) {
            picked.insert(day, at: 0)
            if picked.reduce(0, { $0 + $1.merged }) >= recentMerges { return picked }
        }
        return nil
    }

    /// The repo's own normal: the median day of the two weeks before `recent`.
    /// Nil with too few days or merges to say.
    public static func normal(_ metric: Metric, _ days: [Day], before recent: [Day]) -> Double? {
        guard let first = recent.first?.day, let start = start(ofDay: first) else { return nil }
        let window = Set(self.days(endingAt: start.addingTimeInterval(-86_400), count: normalWindow))
        let before = days.filter { window.contains($0.day) && $0.merged > 0 }
        guard before.count >= normalDays, before.reduce(0, { $0 + $1.merged }) >= normalMerges else { return nil }
        return median(before.compactMap { value(metric, over: [$0]) })
    }

    // MARK: Alerts

    /// How far over normal raises an alert, and how close to it clears one.
    /// Guesses until there are weeks of days to check them against.
    static let raiseRatio = 1.5
    static let clearRatio = 1.25
    /// A standing alert keeps the normal it was raised against this long, so
    /// a jump that lasts doesn't become the normal and clear itself. After
    /// it, the repo's normal is read afresh.
    static let normalKept: TimeInterval = 14 * 86_400

    public struct Alert: Codable, Sendable, Equatable {
        public var metric: Metric
        public var since: Date
        public var value: Double
        /// Nil for `unasked`, which alerts on any.
        public var normal: Double?
        /// For `unasked`: the suites, newest last.
        public var suites: [UnaskedSuite]?

        public init(
            metric: Metric, since: Date, value: Double, normal: Double? = nil, suites: [UnaskedSuite]? = nil
        ) {
            self.metric = metric
            self.since = since
            self.value = value
            self.normal = normal
            self.suites = suites
        }

        /// What tells this alert from a later one of its metric, for a
        /// dismissed Inbox card: when it was raised, or each suite nobody
        /// asked for.
        public var ids: [String] {
            guard metric == .unasked else { return ["\(metric.rawValue)@\(Int(since.timeIntervalSince1970))"] }
            return (suites ?? []).map { "\(metric.rawValue)#\($0.pr)@\(Int($0.at.timeIntervalSince1970))" }
        }

        /// What the Inbox and the Scorecard say.
        public var sentence: String {
            switch metric {
            case .suites:
                "\(Self.text(value)) full suites per merged PR. Normal here is \(Self.text(normal ?? 0))."
            case .branchUpdates:
                "\(Self.text(value)) branch updates per merge. Normal here is \(Self.text(normal ?? 0))."
            case .wait:
                "\(Self.time(value)) from Ship to merge. Normal here is \(Self.time(normal ?? 0))."
            case .personWait:
                "\(Self.time(value)) waiting for a person. Normal here is \(Self.time(normal ?? 0))."
            case .unasked: Self.unaskedSentence(suites ?? [])
            }
        }

        static func unaskedSentence(_ suites: [UnaskedSuite]) -> String {
            let prs = Array(Set(suites.map(\.pr))).sorted().map { "#\($0)" }
            let causes = Array(Set(suites.map { $0.cause == "branch update" ? "a branch update" : "the \($0.cause) label" }))
                .sorted()
            let count = suites.count == 1 ? "A full suite" : "\(suites.count) full suites"
            return "\(count) nobody asked for in the last day, on held PR\(prs.count == 1 ? "" : "s") "
                + "\(prs.joined(separator: ", ")). Started by \(causes.joined(separator: " and "))."
        }

        static func text(_ value: Double) -> String {
            let value = MergeNumbers.shown(value)
            return String(format: value == value.rounded() ? "%.0f" : "%.1f", value)
        }

        /// As the Scorecard writes minutes: `45m`, `2h 59m`.
        static func time(_ minutes: Double) -> String {
            let minutes = Int(minutes.rounded())
            return minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h \(minutes % 60)m"
        }
    }

    /// A number to one decimal, half up. Rounded here once, so the Scorecard,
    /// the Inbox and the CLI never show the same number two ways.
    public static func shown(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    /// The alerts that stand now, given those that stood before. One that goes
    /// on keeps its `since`, so it stays one item.
    public static func alerts(_ days: [Day], standing: [Alert], now: Date) -> [Alert] {
        var result: [Alert] = []
        let dayAgo = now.addingTimeInterval(-86_400)
        let unasked = days.flatMap { $0.unasked ?? [] }.filter { $0.at > dayAgo }.sorted { $0.at < $1.at }
        if let first = unasked.first {
            let since = standing.first { $0.metric == .unasked }?.since ?? first.at
            result.append(Alert(metric: .unasked, since: since, value: Double(unasked.count), suites: unasked))
        }
        guard let recent = recent(days, now: now) else { return result }
        for metric in Metric.allCases where metric != .unasked {
            guard let target = metric.target, let value = value(metric, over: recent) else { continue }
            if let alert = standing.first(where: { $0.metric == metric }), let kept = alert.normal {
                let fresh = now.timeIntervalSince(alert.since) < normalKept
                    ? kept : normal(metric, days, before: recent) ?? kept
                if value > max(target, fresh * clearRatio) {
                    result.append(Alert(metric: metric, since: alert.since, value: value, normal: fresh))
                }
            } else if let normal = normal(metric, days, before: recent),
                      value > target, value >= normal * raiseRatio, value >= normal + metric.smallestRise {
                result.append(Alert(metric: metric, since: now, value: value, normal: normal))
            }
        }
        return result
    }
}
