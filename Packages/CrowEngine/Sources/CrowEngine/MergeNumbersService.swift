import CrowCore
import CrowIPC
import Foundation

/// Keeps ``MergeNumbers`` for the repos this Crow works in (crow#1982,
/// `docs/merge-numbers.md`).
///
/// Every minute, and when someone chooses a setting, it notes which PRs are on
/// Hold and which on Ship, which GitHub can't always give later. Every quarter
/// of an hour it reads each repo's workflow runs and PR timelines from GitHub
/// for the days that can still change, counts them, and works out which alerts
/// stand. The counts come from GitHub
/// and not from what crowd saw, so a suite cancelled between two polls, one
/// another person's Crow started, and one from while crowd was off all count.
///
/// The days, those notes and standing alerts are in one file beside crowd's
/// store. Lost or damaged, the days are read from GitHub again.
@MainActor
public final class MergeNumbersService {
    // MARK: I/O

    public struct IO: Sendable {
        /// Every PR of the repo updated since a moment, those updated while
        /// this reads too. Throws rather than leave one out.
        public var prs: @Sendable (_ repo: String, _ since: Date) async throws -> [MergeNumbers.PR]
        /// Runs pull requests started between two moments; of one workflow
        /// file, or of all.
        public var runs: @Sendable (_ repo: String, _ workflow: String?, _ from: Date, _ to: Date) async throws
            -> [MergeNumbers.Run]
        /// The workflow files that hold the `CI Gate` job.
        public var gatedWorkflows: @Sendable (_ repo: String) async throws -> [String]
        public var now: @Sendable () -> Date

        public init(
            prs: @escaping @Sendable (String, Date) async throws -> [MergeNumbers.PR],
            runs: @escaping @Sendable (String, String?, Date, Date) async throws -> [MergeNumbers.Run],
            gatedWorkflows: @escaping @Sendable (String) async throws -> [String],
            now: @escaping @Sendable () -> Date = { Date() }
        ) {
            self.prs = prs
            self.runs = runs
            self.gatedWorkflows = gatedWorkflows
            self.now = now
        }
    }

    // MARK: State

    struct RepoRecord: Codable, Equatable {
        var days: [MergeNumbers.Day] = []
        var held: [MergeNumbers.SettingSpan] = []
        var shipped: [MergeNumbers.SettingSpan] = []
        var alerts: [MergeNumbers.Alert] = []
        /// Empty on a repo that doesn't gate its suite on `ci:full`.
        var gatedWorkflows: [String] = []
        var gateCheckedAt: Date?
        var readAt: Date?
        /// ``MergeNumbers/waitRule`` of the crowd that wrote this.
        private var waitRule = MergeNumbers.waitRule

        init() {}

        /// Reads the file an older crowd wrote, whose days count some of a
        /// person's time as Crow's. They keep their other counts, and the next
        /// read counts them again. An alert on the wait goes, because it holds
        /// the old rule's normal, and so does one on a number that is gone.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            days = try c.decode([MergeNumbers.Day].self, forKey: .days)
            held = try c.decode([MergeNumbers.SettingSpan].self, forKey: .held)
            shipped = try c.decodeIfPresent([MergeNumbers.SettingSpan].self, forKey: .shipped) ?? []
            alerts = try c.decode([Known<MergeNumbers.Alert>].self, forKey: .alerts).compactMap(\.value)
            gatedWorkflows = try c.decode([String].self, forKey: .gatedWorkflows)
            gateCheckedAt = try c.decodeIfPresent(Date.self, forKey: .gateCheckedAt)
            readAt = try c.decodeIfPresent(Date.self, forKey: .readAt)
            guard try c.decodeIfPresent(Int.self, forKey: .waitRule) != MergeNumbers.waitRule else { return }
            for i in days.indices { days[i].personWaits = nil }
            alerts.removeAll { $0.metric == .wait }
        }

        /// Nil for a value this build can't read.
        private struct Known<Value: Decodable>: Decodable {
            var value: Value?
            init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
        }
    }

    struct State: Codable, Equatable {
        /// When crowd began noting settings.
        var heldSince: Date?
        /// By `owner/name`, lowercased.
        var repos: [String: RepoRecord] = [:]
    }

    private let appState: AppState
    private let url: URL
    private let io: IO
    private let configProvider: @MainActor () -> AppConfig?
    private(set) var state: State
    /// Why a repo's last read failed. Memory only.
    private(set) var errors: [String: String] = [:]
    /// Repos past ``repoLimit``.
    private(set) var skipped: [String] = []
    private var lastRefresh: Date?
    private var refreshing = false
    private var loop: Task<Void, Never>?
    /// Called when the standing alerts change.
    public var onAlertsChanged: (@MainActor () -> Void)?

    static let refreshInterval: TimeInterval = 15 * 60
    /// Each repo costs GitHub calls, so only the busiest are read.
    static let repoLimit = 10
    /// GraphQL points left below which a refresh waits: the board poll and
    /// the merge watchers need them more.
    static let rateLimitFloor = 1_000
    static let gateRecheck: TimeInterval = 7 * 86_400

    public init(appState: AppState, url: URL, io: IO, configProvider: @escaping @MainActor () -> AppConfig?) {
        self.appState = appState
        self.url = url
        self.io = io
        self.configProvider = configProvider
        state = Self.load(url)
    }

    private static func load(_ url: URL) -> State {
        guard let data = try? Data(contentsOf: url) else { return State() }
        do {
            return try JSONDecoder().decode(State.self, from: data)
        } catch {
            CrowLog.info("[MergeNumbers] \(url.lastPathComponent) can't be read, counting again from GitHub: \(error)")
            return State()
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(state).write(to: url, options: .atomic)
        } catch {
            CrowLog.info("[MergeNumbers] \(url.lastPathComponent) wasn't written: \(error)")
        }
    }

    // MARK: Loop

    /// Tick every minute until ``stop()``. The first refresh waits a few
    /// minutes, so it doesn't compete with the board's first polls.
    public func start(firstRefreshAfter delay: TimeInterval = 180) {
        lastRefresh = io.now().addingTimeInterval(delay - Self.refreshInterval)
        loop?.cancel()
        loop = Task { [self] in
            while !Task.isCancelled {
                await tick()
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    func tick() async {
        noteSettings()
        let now = io.now()
        if let lastRefresh, now.timeIntervalSince(lastRefresh) < Self.refreshInterval { return }
        if let limit = appState.githubRateLimit, limit.remaining < Self.rateLimitFloor, limit.resetAt > now { return }
        await refresh()
    }

    // MARK: Merge settings

    /// The open PRs of live sessions set to `setting`, by repo. `unknown` are
    /// the ones the board hasn't read since crowd started, so whether they are
    /// still open isn't known.
    private func prs(
        setTo setting: SessionAutonomy, config: AppConfig?
    ) -> (open: [String: Set<Int>], unknown: [String: Set<Int>]) {
        var open: [String: Set<Int>] = [:]
        var unknown: [String: Set<Int>] = [:]
        for session in appState.sessions
        where session.kind != .review && session.status != .completed && session.status != .archived {
            let status = appState.prStatus[session.id]
            if status?.isOpen == false { continue }
            let links = appState.links(for: session.id)
            // The setting is the first PR link's, as where it is enforced.
            guard let link = links.first(where: { $0.linkType == .pr }),
                  let (repo, number) = CIQueueTracked.parse(url: link.url),
                  SessionAutonomy.resolve(
                      session: session, links: links, worktrees: appState.worktrees(for: session.id), config: config
                  )?.mode == setting else { continue }
            if status == nil {
                unknown[repo.lowercased(), default: []].insert(number)
            } else {
                open[repo.lowercased(), default: []].insert(number)
            }
        }
        return (open, unknown)
    }

    /// Note which PRs are on Hold and which on Ship now. Not Ask me: Crow may
    /// still update those PRs' branches, and nothing counts them.
    public func noteSettings() {
        let config = configProvider()
        var next = state
        if next.heldSince == nil { next.heldSince = io.now() }
        note(prs(setTo: .hold, config: config), in: \.held, of: &next)
        note(prs(setTo: .ship, config: config), in: \.shipped, of: &next)
        guard next != state else { return }
        state = next
        save()
    }

    private func note(
        _ prs: (open: [String: Set<Int>], unknown: [String: Set<Int>]),
        in key: WritableKeyPath<RepoRecord, [MergeNumbers.SettingSpan]>, of next: inout State
    ) {
        let now = io.now()
        for repo in Set(prs.open.keys).union(next.repos.keys) {
            let numbers = prs.open[repo] ?? []
            // One that isn't known stays as it was.
            let kept = numbers.union(prs.unknown[repo] ?? [])
            var spans = next.repos[repo]?[keyPath: key] ?? []
            for i in spans.indices where spans[i].to == nil && !kept.contains(spans[i].pr) { spans[i].to = now }
            for number in numbers.sorted() where !spans.contains(where: { $0.pr == number && $0.to == nil }) {
                spans.append(.init(pr: number, from: now))
            }
            let oldest = now.addingTimeInterval(TimeInterval(-86_400 * (MergeNumbers.dayCount + 1)))
            spans.removeAll { ($0.to ?? now) < oldest }
            if spans != next.repos[repo]?[keyPath: key] ?? [] {
                next.repos[repo, default: RepoRecord()][keyPath: key] = spans
            }
        }
    }

    // MARK: Reading GitHub

    /// The repos with a session PR in the last 30 days, most PRs first.
    private func activeRepos(now: Date) -> [String] {
        let oldest = now.addingTimeInterval(TimeInterval(-86_400 * MergeNumbers.dayCount))
        var prs: [String: Set<Int>] = [:]
        func add(_ url: String) {
            guard let (repo, number) = CIQueueTracked.parse(url: url), CIQueueControlsStore.isRepoSlug(repo) else { return }
            prs[repo.lowercased(), default: []].insert(number)
        }
        for session in appState.sessions where session.status != .archived && session.status != .completed {
            for link in appState.links(for: session.id) where link.linkType == .pr { add(link.url) }
        }
        for attribution in appState.prAttributions.values where attribution.updatedAt >= oldest { add(attribution.prURL) }
        return prs.sorted { ($1.value.count, $0.key) < ($0.value.count, $1.key) }.map(\.key)
    }

    /// Read every active repo now.
    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let now = io.now()
        lastRefresh = now
        let before = alertsByRepo
        let active = activeRepos(now: now)
        skipped = Array(active.dropFirst(Self.repoLimit))
        for repo in active.prefix(Self.repoLimit) {
            do {
                try await refresh(repo, now: now)
                errors[repo] = nil
            } catch {
                errors[repo] = String(String(describing: error).prefix(300))
                CrowLog.info("[MergeNumbers] \(repo) wasn't read: \(errors[repo] ?? "")")
            }
        }
        // A repo nobody works in any more leaves as its days age out.
        let shown = Set(MergeNumbers.days(endingAt: now))
        for (repo, record) in state.repos {
            var record = record
            record.days.removeAll { !shown.contains($0.day) }
            record.alerts = MergeNumbers.alerts(record.days, standing: record.alerts, now: now)
            let gone = record.days.isEmpty && record.held.isEmpty && record.shipped.isEmpty && !active.contains(repo)
            state.repos[repo] = gone ? nil : record
        }
        save()
        if alertsByRepo != before { onAlertsChanged?() }
    }

    private var alertsByRepo: [String: [MergeNumbers.Alert]] {
        state.repos.mapValues(\.alerts).filter { !$0.value.isEmpty }
    }

    private func refresh(_ repo: String, now: Date) async throws {
        let record = state.repos[repo] ?? RepoRecord()
        let kept = record.days.filter { $0.complete && $0.personWaits != nil }
        let done = Set(kept.map(\.day))
        let missing = MergeNumbers.days(endingAt: now).filter { !done.contains($0) }
        guard let first = missing.first, let start = MergeNumbers.start(ofDay: first) else { return }

        // A PR's last update is after everything that happened on it, so the
        // PRs updated since `start` are all the ones the missing days need.
        // `now` is from before any repo was read: a day that ended since then
        // isn't complete yet.
        let prs = try await io.prs(repo, start)

        var gated = record.gatedWorkflows
        var checkedAt = record.gateCheckedAt
        let usesLabel = !gated.isEmpty || prs.contains(where: \.usesFullSuiteLabel)
        // A repo that uses the label should have a gate, so look again soon.
        let recheck = gated.isEmpty ? Self.refreshInterval : Self.gateRecheck
        if usesLabel, checkedAt.map({ now.timeIntervalSince($0) >= recheck }) ?? true {
            gated = try await io.gatedWorkflows(repo)
            checkedAt = now
        }

        var runs: [MergeNumbers.Run] = []
        for day in missing {
            guard let from = MergeNumbers.start(ofDay: day) else { continue }
            for workflow in gated.isEmpty ? [nil] : gated.map(Optional.some) {
                runs += try await io.runs(repo, workflow, from, from.addingTimeInterval(86_399))
            }
        }

        // Read again: a setting may have been noted during the awaits.
        var next = state.repos[repo] ?? RepoRecord()
        // A PR that closed while crowd was off was held until then, not until
        // crowd was back.
        for pr in prs {
            guard let closed = pr.closedAt ?? pr.mergedAt else { continue }
            for i in next.held.indices where next.held[i].pr == pr.number && next.held[i].from <= closed {
                next.held[i].to = min(next.held[i].to ?? closed, closed)
            }
        }
        let counted = MergeNumbers.count(
            runs: runs, prs: prs, labelGated: !gated.isEmpty, held: next.held, shipped: next.shipped,
            mergesWithoutReview: configProvider()?.mergesWithoutReview(repoSlug: repo) ?? false, heldSince: state.heldSince, days: missing, now: now)
        next.days = (kept + counted).sorted { $0.day < $1.day }
        next.gatedWorkflows = gated
        next.gateCheckedAt = checkedAt
        next.readAt = now
        state.repos[repo] = next
    }

    // MARK: JSON

    private static func round(_ value: Double?) -> JSONValue {
        value.map { .double(MergeNumbers.shown($0)) } ?? .null
    }

    private static func count(_ value: Int?) -> JSONValue { value.map { .int($0) } ?? .null }

    private static func numbers(_ value: (MergeNumbers.Metric) -> Double?) -> [String: JSONValue] {
        Dictionary(uniqueKeysWithValues: MergeNumbers.Metric.allCases.map { ($0.rawValue, round(value($0))) })
    }

    private static func json(_ alert: MergeNumbers.Alert) -> JSONValue {
        .object([
            "metric": .string(alert.metric.rawValue),
            "since": .string(CIQueueController.iso(alert.since)),
            "value": round(alert.value),
            "normal": round(alert.normal),
            "target": round(alert.metric.target),
            "text": .string(alert.sentence),
        ])
    }

    /// `list-sessions`' `merge_alerts`, what the Inbox shows: one entry per
    /// repo with a number off its normal, oldest first, less the alerts whose
    /// card was dismissed.
    public func alertsJSON(dismissed: [String: InboxDismissal] = [:]) -> JSONValue {
        let rows = alertsByRepo.compactMap { repo, all in
            let gone = dismissed[InboxDismissKind.mergeAlert.key(repo)]
            let alerts = all.filter { gone?.covers($0.ids) != true }
            return alerts.isEmpty ? nil : (repo, alerts)
        }.map { (repo: String, alerts: [MergeNumbers.Alert]) in
            (repo: repo, since: alerts.map(\.since).min() ?? .distantPast, alerts: alerts)
        }
        return .array(rows.sorted { ($0.since, $0.repo) < ($1.since, $1.repo) }.map {
            .object([
                "repo": .string($0.repo),
                "since": .string(CIQueueController.iso($0.since)),
                "alerts": .array($0.alerts.map(Self.json)),
            ])
        })
    }

    /// What `repo`'s alerts say now, for a dismissal of its card.
    public func alertIDs(repo: String) -> [String] { alertsByRepo[repo.lowercased()]?.flatMap(\.ids) ?? [] }

    /// `get-merge-numbers`' `pipeline`: per repo, its recent numbers, its own
    /// normal, and its days, newest first. A number that can't be given is
    /// null.
    public func pipelineJSON(repo filter: String? = nil) -> JSONValue {
        let now = io.now()
        let filter = filter?.lowercased()
        // Busiest first, as they are read; then any that only have old days.
        let active = activeRepos(now: now)
        let known = state.repos.filter { !$0.value.days.isEmpty }.keys
        let order = active.filter { !skipped.contains($0) } + known.filter { !active.contains($0) }.sorted()
        let repos: [JSONValue] = order.filter { filter == nil || filter == $0 }.map { repo in
            let record = state.repos[repo] ?? RepoRecord()
            let recent = MergeNumbers.recent(record.days, now: now)
            var row: [String: JSONValue] = [
                "repo": .string(repo),
                "read_at": record.readAt.map { .string(CIQueueController.iso($0)) } ?? .null,
                "error": errors[repo].map { .string($0) } ?? .null,
                "label_gated": .bool(!record.gatedWorkflows.isEmpty),
                "suite_workflows": .array(record.gatedWorkflows.map { .string($0) }),
                "alerts": .array(record.alerts.map(Self.json)),
                "recent": .null,
                "normal": .object(Self.numbers { metric in
                    metric == .unasked ? nil : recent.flatMap { MergeNumbers.normal(metric, record.days, before: $0) }
                }),
            ]
            if let recent, let first = recent.first, let last = recent.last {
                row["recent"] = .object(Self.numbers { MergeNumbers.value($0, over: recent) }.merging([
                    "from": .string(first.day), "to": .string(last.day),
                    "merged": .int(recent.reduce(0) { $0 + $1.merged }),
                    "needed_person": Self.count(MergeNumbers.neededPerson(over: recent)),
                ]) { a, _ in a })
            }
            row["days"] = .array(record.days.reversed().map { day in
                .object(Self.numbers { MergeNumbers.value($0, over: [day]) }.merging([
                    "day": .string(day.day), "merged": .int(day.merged), "suites": .int(day.suites),
                    "needed_person": Self.count(MergeNumbers.neededPerson(over: [day])),
                    "branch_updates": .int(day.branchUpdates), "unmatched_runs": .int(day.unmatchedRuns),
                    "complete": .bool(day.complete),
                ]) { a, _ in a })
            })
            return .object(row)
        }
        return .object([
            "targets": .object(Self.numbers { $0.target }),
            "repos": .array(repos),
            "not_read": .array(skipped.filter { filter == nil || filter == $0 }.map { .string($0) }),
        ])
    }

    /// `get-merge-numbers`' `evals`: per suite, its last run on this machine,
    /// or a null `last` and the command that runs it.
    nonisolated public static func evalsJSON(_ reports: [EvalResults.Report]) -> JSONValue {
        .array(reports.map { report in
            .object([
                "suite": .string(report.suite.rawValue),
                "title": .string(report.suite.title),
                "command": .string(report.suite.command),
                "folder": .string(report.folder),
                "unreadable_runs": .int(report.unreadableRuns),
                "last": report.last.map(json) ?? .null,
            ])
        })
    }

    nonisolated private static func json(_ run: EvalResults.Run) -> JSONValue {
        .object([
            "run": .string(run.name),
            "at": .string(CIQueueController.iso(run.at)),
            "model": run.model.map { .string($0) } ?? .null,
            "commit": run.commit.map { .string($0) } ?? .null,
            "uncommitted": .bool(run.uncommitted),
            "partial": .bool(run.partial),
            "unreadable": .int(run.unreadable),
            "passed": .int(run.passed),
            "total": .int(run.total),
            "cases": .array(run.cases.map { item in
                .object([
                    "name": .string(item.name),
                    "passed": .int(item.passed),
                    "total": .int(item.total),
                    "errors": .int(item.errors),
                    "expected_failure": .bool(item.expectedFailure),
                    "delta": item.delta.map { .double($0) } ?? .null,
                    "change": item.change.map { .string($0.rawValue) } ?? .null,
                    "before": item.before.map {
                        .object([
                            "passed": .int($0.passed), "total": .int($0.total),
                            "at": .string(CIQueueController.iso($0.at)),
                        ])
                    } ?? .null,
                ])
            }),
        ])
    }
}

// MARK: - gh

extension MergeNumbersService.IO {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    /// `gh`, as the CI queue controller runs it: direct argv, `$TMPDIR` cwd,
    /// read-only calls.
    public static func live(
        shell: ShellRunner = ProcessShellRunner(), now: @escaping @Sendable () -> Date = { Date() }
    ) -> Self {
        @Sendable func gh(_ repo: String, _ args: [String]) async throws -> String {
            guard CIQueueControlsStore.isRepoSlug(repo) else { throw Failure(description: "not an owner/name repo") }
            do {
                return try await shell.run(args: ["gh"] + args, env: [:], cwd: NSTemporaryDirectory())
            } catch let ShellRunnerError.nonZeroExit(_, output) {
                throw Failure(description: String(output.prefix(300)))
            }
        }
        return Self(
            prs: { repo, since in
                // Oldest update first, each page starting at the last PR of
                // the one before. A PR updated meanwhile goes to the end, so
                // it is read again. By page number it would move the rest up
                // a place, past the page being read. It also keeps each search
                // under GitHub's 1,000 results.
                let settled = now().addingTimeInterval(-600)
                var prs: [Int: MergeNumbers.PR] = [:]
                var from = since
                var seen = Set<Int>()
                var cursor: String?
                while true {
                    let search = "repo:\(repo) is:pr updated:>=\(CIQueueController.iso(from)) sort:updated-asc"
                    var args = ["api", "graphql", "-f", "query=\(MergeNumbersParse.prQuery)", "-f", "search=\(search)"]
                    if let cursor { args += ["-f", "after=\(cursor)"] }
                    let page = try MergeNumbersParse.prs(try await gh(repo, args))
                    for pr in page.prs { prs[pr.number] = pr }
                    seen.formUnion(page.prs.map(\.number))
                    guard let next = page.next else {
                        // By page number after all, so a place may have moved.
                        if cursor != nil, seen.count < page.total {
                            throw Failure(description: "pull requests changed while they were read; trying again soon")
                        }
                        return Array(prs.values)
                    }
                    // The search index lags, so a PR updated just now can sit
                    // at its old place with its new time. Don't start there.
                    if let last = page.updated.filter({ $0 < settled }).max(), last > from {
                        (from, cursor, seen) = (last, nil, [])
                    } else {
                        cursor = next
                    }
                }
            },
            runs: { repo, workflow, from, to in
                let scope = workflow.map { "workflows/\(($0 as NSString).lastPathComponent)/" } ?? ""
                @Sendable func read(_ from: Date, _ to: Date) async throws -> [MergeNumbers.Run] {
                    var runs: [MergeNumbers.Run] = []
                    for page in 1...10 {
                        let text = try await gh(repo, [
                            "api", "--method", "GET", "repos/\(repo)/actions/\(scope)runs", "-f", "event=pull_request",
                            "-f", "created=\(CIQueueController.iso(from))..\(CIQueueController.iso(to))",
                            "-F", "per_page=100", "-F", "page=\(page)", "--jq", MergeNumbersParse.runsFilter,
                        ])
                        let batch = try MergeNumbersParse.runs(text, repo: repo)
                        runs += batch
                        if batch.count < 100 { return runs }
                    }
                    // GitHub lists 1,000 at most, so there may be more: read
                    // the halves.
                    guard to.timeIntervalSince(from) > 2 else { return runs }
                    let middle = from.addingTimeInterval((to.timeIntervalSince(from) / 2).rounded(.down))
                    return try await read(from, middle) + read(middle.addingTimeInterval(1), to)
                }
                return try await read(from, to)
            },
            gatedWorkflows: { repo in
                // Runs that ended by themselves: the gate waits for the other
                // jobs, so a run still going doesn't have it yet.
                let text = try await gh(repo, [
                    "api", "--method", "GET", "repos/\(repo)/actions/runs", "-f", "event=pull_request",
                    "-f", "status=completed", "-F", "per_page=100", "--jq", MergeNumbersParse.endedRunsFilter,
                ])
                var gated: [String] = []
                var asked = Set<String>()
                for run in try MergeNumbersParse.runs(text, repo: repo) where asked.insert(run.workflow).inserted {
                    let jobs = try await gh(repo, [
                        "api", "repos/\(repo)/actions/runs/\(run.id)/jobs?per_page=100", "--jq", ".jobs[].name",
                    ])
                    if jobs.split(separator: "\n").contains(Substring(CIGateConvention.checkName)) {
                        gated.append(run.workflow)
                    }
                }
                return gated.sorted()
            },
            now: now)
    }
}

/// GitHub's answers as ``MergeNumbers`` facts.
enum MergeNumbersParse {
    /// No nested connection inside the timeline (a commit's parents would be
    /// one): each would cost a GraphQL point per 100 events, 50 times this.
    /// Reviews are a list of their own, so they don't push labels and commits
    /// out of the newest 100.
    static let prQuery = """
    query($search: String!, $after: String) {
      search(type: ISSUE, first: 25, after: $after, query: $search) {
        issueCount
        pageInfo { hasNextPage endCursor }
        nodes { ... on PullRequest {
          number headRefName isCrossRepository createdAt updatedAt mergedAt closedAt reviewDecision
          timelineItems(last: 100, itemTypes: [
            LABELED_EVENT, UNLABELED_EVENT, PULL_REQUEST_COMMIT, HEAD_REF_FORCE_PUSHED_EVENT,
            CONVERT_TO_DRAFT_EVENT, READY_FOR_REVIEW_EVENT
          ]) { nodes {
            __typename
            ... on LabeledEvent { createdAt lbl: label { name } }
            ... on UnlabeledEvent { createdAt lbl: label { name } }
            ... on PullRequestCommit { commit { ...C } }
            ... on HeadRefForcePushedEvent { createdAt beforeCommit { ...C } afterCommit { ...C } }
            ... on ConvertToDraftEvent { createdAt }
            ... on ReadyForReviewEvent { createdAt }
          } }
          reviewItems: timelineItems(last: 100, itemTypes: [
            PULL_REQUEST_REVIEW, REVIEW_DISMISSED_EVENT, REVIEW_REQUESTED_EVENT, REVIEW_REQUEST_REMOVED_EVENT
          ]) { nodes {
            __typename
            ... on PullRequestReview { id state submittedAt author { login } commit { oid } }
            ... on ReviewDismissedEvent { createdAt previousReviewState review { id } }
            ... on ReviewRequestedEvent { createdAt requestedReviewer { ...R } }
            ... on ReviewRequestRemovedEvent { createdAt requestedReviewer { ...R } }
          } }
        } }
      }
    }
    fragment R on RequestedReviewer { __typename ... on User { login } ... on Mannequin { login } }
    fragment C on Commit { oid authoredDate committedDate messageHeadline additions deletions }
    """

    static let runsFilter = runsFilter(where: "true")
    static let endedRunsFilter = runsFilter(where: #".conclusion == "success" or .conclusion == "failure""#)

    private static func runsFilter(where condition: String) -> String {
        "[.workflow_runs[] | select(\(condition)) | {id, path, branch: .head_branch, sha: .head_sha, "
            + "at: .created_at, from: .head_repository.full_name}]"
    }

    private struct RunRow: Decodable {
        var id: Int
        var path: String
        var branch: String?
        var sha: String
        var at: String
        var from: String?
    }

    static func runs(_ text: String, repo: String) throws -> [MergeNumbers.Run] {
        try JSONDecoder().decode([RunRow].self, from: Data(text.utf8)).compactMap { row in
            guard let at = CIQueueGitHubParse.date(row.at) else { return nil }
            return MergeNumbers.Run(
                // A path can carry the ref it ran from: `…/ci.yml@refs/heads/x`.
                id: row.id, workflow: row.path.split(separator: "@").first.map(String.init) ?? row.path,
                branch: row.branch ?? "", sha: row.sha, createdAt: at,
                fromFork: row.from.map { $0.caseInsensitiveCompare(repo) != .orderedSame } ?? true)
        }
    }

    /// One page: its PRs, when each was updated, the next page's cursor, and
    /// how many PRs the search has in all.
    static func prs(_ text: String) throws -> (prs: [MergeNumbers.PR], updated: [Date], next: String?, total: Int) {
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let search = (root["data"] as? [String: Any])?["search"] as? [String: Any] else {
            throw MergeNumbersService.IO.Failure(description: "GitHub's answer has no pull requests: \(text.prefix(200))")
        }
        let page = search["pageInfo"] as? [String: Any]
        let next = page?["hasNextPage"] as? Bool == true ? page?["endCursor"] as? String : nil
        let nodes = CIQueueGitHubParse.nodes(search)
        return (
            nodes.compactMap(pr), nodes.compactMap { CIQueueGitHubParse.date($0["updatedAt"]) }, next,
            search["issueCount"] as? Int ?? 0)
    }

    private static func pr(_ node: [String: Any]) -> MergeNumbers.PR? {
        guard let number = node["number"] as? Int, let created = CIQueueGitHubParse.date(node["createdAt"]) else { return nil }
        var pr = MergeNumbers.PR(
            number: number, branch: node["headRefName"] as? String ?? "",
            fromFork: node["isCrossRepository"] as? Bool ?? false, createdAt: created,
            mergedAt: CIQueueGitHubParse.date(node["mergedAt"]), closedAt: CIQueueGitHubParse.date(node["closedAt"]))
        var labels: [MergeNumbers.LabelEvent] = []
        var drafts: [MergeNumbers.DraftEvent] = []
        func note(_ commit: [String: Any]) {
            guard let oid = commit["oid"] as? String, pr.pushes[oid] == nil,
                  let at = CIQueueGitHubParse.date(commit["committedDate"]) else { return }
            pr.pushes[oid] = .init(
                at: at, isBranchUpdate: MergeNumbers.isMergeSubject(commit["messageHeadline"] as? String ?? ""))
        }
        // The PR's commits as they are now, in order, and the heads that
        // force-pushes made.
        var listed: [(id: String, authored: Date?)] = []
        var forced = Set<String>()
        for event in CIQueueGitHubParse.nodes(node["timelineItems"]) {
            let at = CIQueueGitHubParse.date(event["createdAt"])
            switch event["__typename"] as? String {
            case "LabeledEvent", "UnlabeledEvent":
                guard let at, let name = (event["lbl"] as? [String: Any])?["name"] as? String else { continue }
                labels.append(.init(at: at, name: name, added: event["__typename"] as? String == "LabeledEvent"))
            case "PullRequestCommit":
                guard let commit = event["commit"] as? [String: Any], let oid = commit["oid"] as? String else { continue }
                note(commit)
                listed.append((oid, CIQueueGitHubParse.date(commit["authoredDate"])))
            case "HeadRefForcePushedEvent":
                // The replaced commit is in no other event, so note it too.
                let before = event["beforeCommit"] as? [String: Any]
                if let before { note(before) }
                guard let at, let after = event["afterCommit"] as? [String: Any], let oid = after["oid"] as? String
                else { continue }
                let rebased = before.map { MergeNumbers.isRebase(before: identity($0), after: identity(after)) } ?? false
                pr.pushes[oid] = .init(at: at, isBranchUpdate: rebased)
                forced.insert(oid)
            case "ConvertToDraftEvent", "ReadyForReviewEvent":
                guard let at else { continue }
                drafts.append(.init(at: at, draft: event["__typename"] as? String == "ConvertToDraftEvent"))
            default: continue
            }
        }
        let lastForced = listed.lastIndex { forced.contains($0.id) } ?? 0
        for (place, commit) in listed.enumerated() {
            pr.pushes[commit.id]?.place = place
            // Under a force-pushed head, so that push may only have moved it.
            if place < lastForced, !forced.contains(commit.id), let authored = commit.authored {
                pr.pushes[commit.id]?.workAt = authored
            }
        }
        pr.hasReviewDecision = node["reviewDecision"] is String
        pr.labelEvents = labels.sorted { $0.at < $1.at }
        pr.draftEvents = drafts.sorted { $0.at < $1.at }
        (pr.reviews, pr.reviewRequests) = reviews(CIQueueGitHubParse.nodes(node["reviewItems"]))
        return pr
    }

    private static func reviews(_ events: [[String: Any]]) -> ([MergeNumbers.Review], [MergeNumbers.ReviewRequest]) {
        var reviews: [MergeNumbers.Review] = []
        var requests: [MergeNumbers.ReviewRequest] = []
        // A dismissed review no longer says what it was; its dismissal does.
        var dismissed: [String: (state: String?, at: Date)] = [:]
        for event in events where event["__typename"] as? String == "ReviewDismissedEvent" {
            guard let id = (event["review"] as? [String: Any])?["id"] as? String,
                  let at = CIQueueGitHubParse.date(event["createdAt"]) else { continue }
            dismissed[id] = (event["previousReviewState"] as? String, at)
        }
        for event in events {
            switch event["__typename"] as? String {
            case "PullRequestReview":
                guard let at = CIQueueGitHubParse.date(event["submittedAt"]) else { continue }
                let dismissal = (event["id"] as? String).flatMap { dismissed[$0] }
                let verdict: MergeNumbers.Review.Verdict = switch dismissal?.state ?? event["state"] as? String {
                case "APPROVED": .approved
                case "CHANGES_REQUESTED": .changesRequested
                default: .comment
                }
                reviews.append(.init(
                    at: at, reviewer: (event["author"] as? [String: Any])?["login"] as? String ?? "", verdict: verdict,
                    commit: (event["commit"] as? [String: Any])?["oid"] as? String, dismissedAt: dismissal?.at))
            case "ReviewRequestedEvent", "ReviewRequestRemovedEvent":
                let reviewer = event["requestedReviewer"] as? [String: Any]
                // An App that is asked isn't a person to wait for.
                guard let at = CIQueueGitHubParse.date(event["createdAt"]), reviewer?["__typename"] as? String != "Bot"
                else { continue }
                requests.append(.init(
                    at: at, reviewer: reviewer?["login"] as? String,
                    removed: event["__typename"] as? String == "ReviewRequestRemovedEvent"))
            default: continue
            }
        }
        return (reviews.sorted { $0.at < $1.at }, requests.sorted { $0.at < $1.at })
    }

    private static func identity(_ commit: [String: Any])
        -> (authored: String, subject: String, additions: Int, deletions: Int) {
        (commit["authoredDate"] as? String ?? "", commit["messageHeadline"] as? String ?? "",
         commit["additions"] as? Int ?? 0, commit["deletions"] as? Int ?? 0)
    }
}
