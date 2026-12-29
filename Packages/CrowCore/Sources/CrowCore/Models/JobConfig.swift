import Foundation

/// A scheduled job: one or more prompts that fire automatically on a schedule.
///
/// What a run does depends on `target` (CROW-1606):
/// - `.repo` (the original shape): the scheduler resolves `repo` under
///   `{devRoot}/{workspace}/` — cloning it on demand if it isn't checked out
///   yet — then creates a fresh worktree + session + agent terminal there and
///   sends `prompts` in order.
/// - `.manager`: the prompts go to an existing Manager, looked up on each run:
///   typed into its agent terminal, or one turn each when it runs on the SDK
///   runtime (crow#1980). No repo, worktree, branch or session is created. A
///   run whose Manager is gone opens another and points the job at it.
/// - `.newManager`: each run opens a fresh Manager tagged with `workspace`
///   (`create-manager` semantics), seeded with the first prompt.
///
/// Persisted as part of `AppConfig` in `{devRoot}/.claude/config.json`.
///
/// Like `WorkspaceInfo`, decoding is forward-compatible: missing keys fall back
/// to defaults so older config files keep working.
public struct JobConfig: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var name: String
    /// Workspace name (matches `WorkspaceInfo.name`). For a `.repo` job, the
    /// repo's parent folder under the dev root and the source of its
    /// provider/host; for a `.newManager` job, the new Manager's workspace tag.
    /// For a `.manager` job, the workspace its Manager was tagged with at the
    /// last run: where a run opens another one once that Manager is gone
    /// (crow#1980). Empty until a run recorded it.
    public var workspace: String
    /// The repo as an `owner/repo` slug (chosen from the workspace's provider).
    /// Its last path component is the local folder name under the workspace.
    /// Empty for a Manager job, and not encoded then.
    public var repo: String
    /// Ordered prompts. The first launches the agent (or is the first one sent
    /// to a Manager); the rest are sent after it.
    public var prompts: [String]
    public var schedule: JobSchedule
    public var enabled: Bool
    /// What a run starts in (CROW-1606). Missing in older files: `.repo`.
    public var target: JobTarget
    /// When the job last fired. Runtime state, persisted so restarts don't replay.
    /// Always `nil` on a shared job: its last run is the newest claim ref in the
    /// shared repo, not a field (ADR 0036).
    public var lastRunAt: Date?
    /// The most recent runs, newest first, at most `maxRunRecords` (CROW-1606).
    /// Runtime state like `lastRunAt`: written by the scheduler, never edited.
    public var runs: [JobRunRecord]
    public var createdAt: Date
    /// A shared job's definition lives in the shared jobs repo, every machine
    /// that takes part sees it, and one machine fires it per period (CROW-1607,
    /// ADR 0036). `false` for every job in `AppConfig.jobs`.
    public var shared: Bool
    /// IANA time zone the schedule is read in, e.g. `"America/New_York"`. `nil`
    /// means the firing machine's zone, which is what every local job has always
    /// used. A shared job always carries one, so `09:00` is the same instant on
    /// every machine.
    public var timeZone: String?
    /// A shared job's bookkeeping in `jobs.json`: where its periods count from
    /// and who last changed it (ADR 0036). `nil` on every local job, and set by
    /// the shared store, never by a caller.
    public var sharedRecord: SharedJobRecord?
    /// Where a repo job's runs run their agent (crow#1633): in a terminal, or
    /// on the SDK runtime, one turn per prompt. `nil` follows the per-kind
    /// default, `sdkRuntime.byKind.job`. A run uses the SDK only while the
    /// global flag is on and the job agent is Claude Code; otherwise it runs
    /// in a terminal. A Manager job runs on its Manager's runtime; `terminal`
    /// here keeps a fresh one off the SDK (crow#1980).
    /// Missing in older files, and an unknown value reads as `nil`.
    public var agentRuntime: AgentRuntime?

    /// How many run records a job keeps.
    public static let maxRunRecords = 20

    public init(
        id: UUID = UUID(),
        name: String,
        workspace: String,
        repo: String,
        prompts: [String],
        schedule: JobSchedule,
        enabled: Bool = true,
        target: JobTarget = .repo,
        lastRunAt: Date? = nil,
        runs: [JobRunRecord] = [],
        createdAt: Date = Date(),
        shared: Bool = false,
        timeZone: String? = nil,
        sharedRecord: SharedJobRecord? = nil,
        agentRuntime: AgentRuntime? = nil
    ) {
        self.id = id
        self.name = name
        self.workspace = workspace
        self.repo = repo
        self.prompts = prompts
        self.schedule = schedule
        self.enabled = enabled
        self.target = target
        self.lastRunAt = lastRunAt
        self.runs = runs
        self.createdAt = createdAt
        self.shared = shared
        self.timeZone = timeZone
        self.sharedRecord = sharedRecord
        self.agentRuntime = agentRuntime
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        workspace = try container.decodeIfPresent(String.self, forKey: .workspace) ?? ""
        repo = try container.decodeIfPresent(String.self, forKey: .repo) ?? ""
        prompts = try container.decodeIfPresent([String].self, forKey: .prompts) ?? []
        schedule = try container.decodeIfPresent(JobSchedule.self, forKey: .schedule) ?? .interval(seconds: 86400)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        target = JobTarget.decode(
            kind: try? container.decodeIfPresent(String.self, forKey: .target),
            managerSessionID: try? container.decodeIfPresent(UUID.self, forKey: .managerSessionId))
        lastRunAt = try container.decodeIfPresent(Date.self, forKey: .lastRunAt)
        // History is advisory: a record this build can't read must never cost
        // the operator their whole config, so a bad array decodes as empty.
        runs = (try? container.decodeIfPresent([JobRunRecord].self, forKey: .runs)) ?? []
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        shared = try container.decodeIfPresent(Bool.self, forKey: .shared) ?? false
        timeZone = try container.decodeIfPresent(String.self, forKey: .timeZone)
        sharedRecord = try container.decodeIfPresent(SharedJobRecord.self, forKey: .sharedRecord)
        // Read as a string: `AgentRuntime`'s own decoder maps an unknown value
        // to `.terminal`, but here it must mean "follow the default".
        agentRuntime = ((try? container.decodeIfPresent(String.self, forKey: .agentRuntime)) ?? nil)
            .flatMap(AgentRuntime.init(rawValue:))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(workspace, forKey: .workspace)
        // A Manager job has no repo (CROW-1606), so it carries no `repo` key.
        if target == .repo { try container.encode(repo, forKey: .repo) }
        try container.encode(prompts, forKey: .prompts)
        try container.encode(schedule, forKey: .schedule)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(target.kind, forKey: .target)
        if case .manager(let sessionID) = target {
            try container.encode(sessionID, forKey: .managerSessionId)
        }
        try container.encodeIfPresent(lastRunAt, forKey: .lastRunAt)
        try container.encode(runs, forKey: .runs)
        try container.encode(createdAt, forKey: .createdAt)
        // As the synthesized encoding wrote them (CROW-1607).
        try container.encode(shared, forKey: .shared)
        try container.encodeIfPresent(timeZone, forKey: .timeZone)
        try container.encodeIfPresent(sharedRecord, forKey: .sharedRecord)
        try container.encodeIfPresent(agentRuntime, forKey: .agentRuntime)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, workspace, repo, prompts, schedule, enabled, target, managerSessionId
        case lastRunAt, runs, createdAt, shared, timeZone, sharedRecord, agentRuntime
    }

    /// Add `record` to the front of `runs`, keeping at most `maxRunRecords`.
    /// `lastRunAt` moves to `record.at` when `advancesSchedule`, so the next
    /// run is due one schedule step after it. Returns whether anything
    /// changed, so a caller can skip writing the config.
    ///
    /// A failure that doesn't advance the schedule is retried on the next
    /// scheduler tick (a repo job whose clone keeps failing). While it repeats
    /// the same failure, the streak keeps its first record instead of pushing
    /// every useful one out of the history.
    /// Its second failure marks that record `repeated`.
    @discardableResult
    public mutating func recordRun(_ record: JobRunRecord, advancesSchedule: Bool) -> Bool {
        if advancesSchedule { lastRunAt = record.at }
        return runs.record(record, retried: !advancesSchedule)
    }

    /// The failures this job has had in a row, while it is one the operator
    /// should see (crow#1980): it is on, and failed at least twice since it
    /// last succeeded. Nil otherwise.
    public var failing: JobFailureStreak? { enabled ? runs.failureStreak.flatMap { $0.count >= 2 ? $0 : nil } : nil }

    /// Note the workspace of the Manager job `id` ran in (crow#1980). Returns
    /// whether anything changed.
    public static func noteManagerWorkspace(_ workspace: String, job id: UUID, in jobs: inout [JobConfig]) -> Bool {
        guard let index = jobs.firstIndex(where: { $0.id == id }), case .manager = jobs[index].target,
              jobs[index].workspace != workspace else { return false }
        jobs[index].workspace = workspace
        return true
    }

    /// Point every job aimed at the Manager `gone` at `new` (crow#1980).
    /// Returns whether anything changed.
    public static func replaceManager(
        _ gone: UUID, with new: UUID, workspace: String, in jobs: inout [JobConfig]
    ) -> Bool {
        var changed = false
        for index in jobs.indices where jobs[index].target == .manager(sessionID: gone) {
            jobs[index].target = .manager(sessionID: new)
            jobs[index].workspace = workspace
            changed = true
        }
        return changed
    }

    /// `incoming` with each job's run state (`lastRunAt`, `runs`) taken from
    /// the same job in `current` (CROW-1606).
    ///
    /// The web Settings modal re-sends every job it loaded when it saves, so a
    /// run recorded while it was open would otherwise be rolled back: the
    /// history lost, and an older `lastRunAt` making the job due again.
    /// `lastRunAt` keeps the later of the two; `runs` is the scheduler's alone.
    ///
    /// The scheduler also moves a job off a Manager that is gone
    /// (``replaceManager(_:with:workspace:in:)``, crow#1980). A job sent back
    /// to one that doesn't exist (`managerExists`) keeps the Manager it was
    /// moved to, and one sent without its Manager's noted workspace keeps that.
    public static func preservingRunState(
        _ incoming: [JobConfig], current: [JobConfig], managerExists: (UUID) -> Bool
    ) -> [JobConfig] {
        let byID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return incoming.map { job in
            guard let stored = byID[job.id] else { return job }
            var merged = job
            merged.runs = stored.runs
            switch (job.lastRunAt, stored.lastRunAt) {
            case let (mine?, theirs?): merged.lastRunAt = max(mine, theirs)
            case (nil, let theirs): merged.lastRunAt = theirs
            default: break
            }
            if case .manager(let mine) = job.target, case .manager(let theirs) = stored.target {
                if mine != theirs, !managerExists(mine) {
                    merged.target = stored.target
                    merged.workspace = stored.workspace
                } else if mine == theirs, job.workspace.isEmpty {
                    merged.workspace = stored.workspace
                }
            }
            return merged
        }
    }

    /// Validate an IANA time zone identifier, returning an error message or
    /// `nil` if Foundation knows it.
    public static func validateTimeZone(_ identifier: String) -> String? {
        TimeZone(identifier: identifier) == nil ? "Unknown time zone '\(identifier)'" : nil
    }

    /// `calendar`, read in this job's `timeZone` when it has one.
    public func scheduleCalendar(_ calendar: Calendar = .current) -> Calendar {
        guard let id = timeZone, let zone = TimeZone(identifier: id) else { return calendar }
        var copy = calendar
        copy.timeZone = zone
        return copy
    }

    /// Where a shared job's periods count from: its last schedule edit, else
    /// its creation (ADR 0036).
    public var periodsFrom: Date { sharedRecord?.periodsFrom ?? createdAt }

    /// Validate a job name, returning an error message or `nil` if valid.
    public static func validateName(_ name: String, existingNames: [String]) -> String? {
        if name.isEmpty {
            return "Name is required"
        }
        let lowercased = name.lowercased()
        if existingNames.contains(where: { $0.lowercased() == lowercased }) {
            return "A job with this name already exists"
        }
        return nil
    }

    /// A new job seeded from this one as the starting point for a duplicate:
    /// fresh `id` + `createdAt`, cleared `lastRunAt` and `runs`, and
    /// `enabled = false` so it can't fire before the user reviews it.
    /// `workspace`, `repo`, `target`, `prompts`, `schedule` and `agentRuntime`
    /// are copied verbatim. The name is made unique against
    /// `existingNames` by appending " copy" (then " copy 2", " copy 3", …).
    /// A shared job's copy is shared too, in the same time zone.
    public func duplicated(existingNames: [String]) -> JobConfig {
        JobConfig(
            id: UUID(),
            name: Self.uniqueCopyName(of: name, existingNames: existingNames),
            workspace: workspace,
            repo: repo,
            prompts: prompts,
            schedule: schedule,
            enabled: false,
            target: target,
            lastRunAt: nil,
            runs: [],
            createdAt: Date(),
            shared: shared,
            timeZone: timeZone,
            agentRuntime: agentRuntime
        )
    }

    /// Builds a "<base> copy" name absent from `existingNames` (case-insensitive,
    /// matching `validateName`), escalating to " copy 2", " copy 3", … on collision.
    static func uniqueCopyName(of base: String, existingNames: [String]) -> String {
        let taken = Set(existingNames.map { $0.lowercased() })
        let first = "\(base) copy"
        if !taken.contains(first.lowercased()) { return first }
        var n = 2
        while taken.contains("\(base) copy \(n)".lowercased()) { n += 1 }
        return "\(base) copy \(n)"
    }

    /// The next time this job should fire strictly after `reference`.
    ///
    /// The scheduler treats the job as due when
    /// `nextRunDate(after: lastRunAt ?? createdAt) <= now`. Returns `nil` for an
    /// unsatisfiable schedule (e.g. a non-positive interval). A job with a
    /// `timeZone` reads its schedule in that zone.
    public func nextRunDate(after reference: Date, calendar: Calendar = .current) -> Date? {
        schedule.nextRunDate(after: reference, calendar: scheduleCalendar(calendar))
    }
}

/// What a job's run starts in (CROW-1606).
///
/// Encoded flat on `JobConfig`: `"target": "repo" | "manager" | "newManager"`,
/// plus `managerSessionId` for `.manager`.
public enum JobTarget: Sendable, Equatable, Hashable {
    /// A fresh worktree + session in the job's `repo` (the original shape).
    case repo
    /// An existing Manager session. Each run sends the prompts to its agent,
    /// waiting for it to be idle first.
    case manager(sessionID: UUID)
    /// A fresh Manager tagged with the job's `workspace`, opened by each run.
    case newManager

    /// Whether the job runs in a Manager rather than a repo worktree.
    public var isManager: Bool { self != .repo }

    /// Whether a shared job may have this target (ADR 0036, #1709): a repo,
    /// or a fresh Manager, which any machine can open. Never an existing
    /// Manager: its session id names a Manager on one machine.
    public var canBeShared: Bool {
        if case .manager = self { return false }
        return true
    }

    /// The `target` string written to JSON.
    public var kind: String {
        switch self {
        case .repo: "repo"
        case .manager: "manager"
        case .newManager: "newManager"
        }
    }

    /// The target a stored `target` / `managerSessionId` pair names. Anything
    /// unreadable is `.repo`: with no repo it fails to launch rather than
    /// sending prompts somewhere nobody chose.
    static func decode(kind: String?, managerSessionID: UUID?) -> JobTarget {
        switch kind {
        case "manager": managerSessionID.map { .manager(sessionID: $0) } ?? .repo
        case "newManager": .newManager
        default: .repo
        }
    }
}

/// One run of a job, as its history shows it (CROW-1606).
public struct JobRunRecord: Codable, Sendable, Equatable {
    public enum Outcome: String, Codable, Sendable {
        /// A repo job created its worktree and session.
        case launched
        /// A Manager job sent its prompts (or opened its fresh Manager).
        case sent
        /// Nothing was sent this time: the Manager stayed busy, or the job was
        /// changed first.
        case skipped
        /// The run could not start; `detail` says why.
        case failed
    }

    /// When the run started.
    public var at: Date
    public var outcome: Outcome
    /// The session the run used: the new job session, or the Manager.
    public var sessionID: UUID?
    /// How long the run waited for a busy Manager. Nil when it didn't wait.
    public var waitedSeconds: Int?
    /// Why it was skipped or failed, in a sentence.
    public var detail: String?
    /// Started by `crow job run` / Run now rather than by the schedule.
    public var manual: Bool
    /// An SDK run (crow#1980) whose last turn hasn't ended: whether it works
    /// isn't known yet. Always false for a terminal run, which Crow can't tell.
    public var running: Bool
    /// When an SDK run's last turn ended.
    public var finishedAt: Date?
    /// For a record added after its run's own (a later prompt that never went
    /// in), that run's `at`.
    public var runStartedAt: Date?
    /// The run failed, and its retries since failed the same way. They aren't
    /// recorded one by one.
    public var repeated: Bool
    /// On the oldest failure of a streak whose first ones left the history:
    /// when the streak started.
    public var streakSince: Date?

    public init(
        at: Date, outcome: Outcome, sessionID: UUID? = nil,
        waitedSeconds: Int? = nil, detail: String? = nil, manual: Bool = false,
        running: Bool = false, finishedAt: Date? = nil, runStartedAt: Date? = nil, repeated: Bool = false,
        streakSince: Date? = nil
    ) {
        self.at = at
        self.outcome = outcome
        self.sessionID = sessionID
        self.waitedSeconds = waitedSeconds
        self.detail = detail
        self.manual = manual
        self.running = running
        self.finishedAt = finishedAt
        self.runStartedAt = runStartedAt
        self.repeated = repeated
        self.streakSince = streakSince
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        at = try container.decode(Date.self, forKey: .at)
        // An outcome a newer build wrote reads as `failed`, not as an error.
        outcome = (try? container.decode(Outcome.self, forKey: .outcome)) ?? .failed
        sessionID = try container.decodeIfPresent(UUID.self, forKey: .sessionID)
        waitedSeconds = try container.decodeIfPresent(Int.self, forKey: .waitedSeconds)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        manual = try container.decodeIfPresent(Bool.self, forKey: .manual) ?? false
        running = try container.decodeIfPresent(Bool.self, forKey: .running) ?? false
        finishedAt = try container.decodeIfPresent(Date.self, forKey: .finishedAt)
        runStartedAt = try container.decodeIfPresent(Date.self, forKey: .runStartedAt)
        repeated = try container.decodeIfPresent(Bool.self, forKey: .repeated) ?? false
        streakSince = try container.decodeIfPresent(Date.self, forKey: .streakSince)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(at, forKey: .at)
        try container.encode(outcome, forKey: .outcome)
        try container.encodeIfPresent(sessionID, forKey: .sessionID)
        try container.encodeIfPresent(waitedSeconds, forKey: .waitedSeconds)
        try container.encodeIfPresent(detail, forKey: .detail)
        try container.encode(manual, forKey: .manual)
        if running { try container.encode(running, forKey: .running) }
        try container.encodeIfPresent(finishedAt, forKey: .finishedAt)
        try container.encodeIfPresent(runStartedAt, forKey: .runStartedAt)
        if repeated { try container.encode(repeated, forKey: .repeated) }
        try container.encodeIfPresent(streakSince, forKey: .streakSince)
    }

    private enum CodingKeys: String, CodingKey {
        case at, outcome, sessionID = "sessionId", waitedSeconds, detail, manual
        case running, finishedAt, runStartedAt, repeated, streakSince
    }
}

/// How an SDK run ended (crow#1980): what `[JobRunRecord].end` writes into the
/// run's own record.
public struct JobRunEnd: Sendable, Equatable {
    public var at: Date
    /// Whether the run failed: its record's outcome becomes `failed`.
    public var failed: Bool
    /// Whether it ended before anything was sent, without failing: its
    /// record's outcome becomes `skipped`, so it doesn't read as a success.
    public var skipped: Bool
    /// Why it failed, or why it ended early without failing.
    public var detail: String?

    public init(at: Date, failed: Bool = false, skipped: Bool = false, detail: String? = nil) {
        self.at = at
        self.failed = failed
        self.skipped = skipped
        self.detail = detail
    }
}

/// The failures a job has had since it last succeeded (crow#1980).
public struct JobFailureStreak: Sendable, Equatable {
    /// Failed runs in a row. A run retried every tick counts twice, however
    /// often it was retried (`repeated`).
    public var count: Int
    /// When the first of them started, also once the history lost it.
    public var since: Date
    /// The latest failure's reason and session.
    public var error: String?
    public var sessionID: UUID?
    /// Whether some of them stand for more retries than `count` says.
    public var repeated: Bool

    public init(count: Int, since: Date, error: String? = nil, sessionID: UUID? = nil, repeated: Bool = false) {
        self.count = count
        self.since = since
        self.error = error
        self.sessionID = sessionID
        self.repeated = repeated
    }
}

/// A job's run history, newest first: `JobConfig.runs`, and crowd's own log of
/// a shared job's runs on this machine.
extension Array where Element == JobRunRecord {
    /// Add `record` to the front, keeping at most `JobConfig.maxRunRecords`.
    /// `retried`: the run is tried again on the next tick, so while it repeats
    /// the newest record's failure it only marks that record `repeated`, once.
    /// Returns whether anything changed.
    @discardableResult
    public mutating func record(_ record: JobRunRecord, retried: Bool) -> Bool {
        if retried, record.outcome == .failed, let newest = first,
           newest.outcome == .failed, newest.detail == record.detail,
           newest.manual == record.manual, newest.sessionID == record.sessionID {
            guard !newest.repeated else { return false }
            self[0].repeated = true
            return true
        }
        insert(record, at: 0)
        while count > JobConfig.maxRunRecords {
            // While the job is failing, skips make room first: enough of them
            // would otherwise push its failures out, and it would read as fine.
            let streak = failureStreak
            let skip = streak == nil ? nil : lastIndex { $0.outcome == .skipped }
            remove(at: skip ?? count - 1)
            // Without its first failure the streak would seem to start later.
            if let streak, let kept = failureStreak, kept.since > streak.since,
               let oldest = lastIndex(where: { $0.outcome == .failed }) {
                self[oldest].streakSince = streak.since
            }
        }
        return true
    }

    /// Write how the SDK run that started at `startedAt` in `sessionID` ended.
    /// Returns false when no such run is still running.
    @discardableResult
    public mutating func end(startedAt: Date, sessionID: UUID, _ end: JobRunEnd) -> Bool {
        guard let index = firstIndex(where: {
            $0.running && $0.sessionID == sessionID && abs($0.at.timeIntervalSince(startedAt)) < 1
        }) else { return false }
        self[index].running = false
        self[index].finishedAt = end.at
        if end.failed { self[index].outcome = .failed } else if end.skipped { self[index].outcome = .skipped }
        if let detail = end.detail { self[index].detail = detail }
        return true
    }

    /// The failures since the last success. A skipped run, and one still
    /// running, are neither, so they don't end the streak.
    public var failureStreak: JobFailureStreak? {
        var streak: JobFailureStreak?
        // Runs already counted by a record added after their own.
        var counted: Set<Date> = []
        for record in self {
            let run = record.runStartedAt ?? record.at
            if counted.contains(run) || record.running || record.outcome == .skipped { continue }
            guard record.outcome == .failed else { return streak }
            counted.insert(run)
            var next = streak ?? JobFailureStreak(
                count: 0, since: run, error: record.detail, sessionID: record.sessionID)
            next.count += record.repeated ? 2 : 1
            next.since = run
            next.repeated = next.repeated || record.repeated
            streak = next
        }
        // No success is left in the history, so the streak may have begun
        // before it.
        if let since = compactMap(\.streakSince).min() { streak?.since = since }
        return streak
    }
}

/// How often a `JobConfig` fires.
///
/// Encoded with a `type` discriminator (`"interval"` / `"dailyAt"`) so the JSON
/// stays readable and tolerant of future cases.
public enum JobSchedule: Codable, Sendable, Equatable {
    /// Fire every `seconds` after the previous run (or after `createdAt`).
    case interval(seconds: Int)
    /// Fire daily at `hour`:`minute` (local time) on the given `weekdays`.
    /// Weekday integers follow `Calendar`'s convention (1 = Sunday … 7 = Saturday).
    /// An empty set means every day.
    case dailyAt(hour: Int, minute: Int, weekdays: Set<Int>)

    private enum CodingKeys: String, CodingKey {
        case type, seconds, hour, minute, weekdays
    }

    private enum Kind: String, Codable {
        case interval, dailyAt
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .interval(let seconds):
            try c.encode(Kind.interval, forKey: .type)
            try c.encode(seconds, forKey: .seconds)
        case .dailyAt(let hour, let minute, let weekdays):
            try c.encode(Kind.dailyAt, forKey: .type)
            try c.encode(hour, forKey: .hour)
            try c.encode(minute, forKey: .minute)
            try c.encode(weekdays.sorted(), forKey: .weekdays)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(Kind.self, forKey: .type)
        switch type {
        case .interval:
            self = .interval(seconds: try c.decode(Int.self, forKey: .seconds))
        case .dailyAt:
            let hour = try c.decode(Int.self, forKey: .hour)
            let minute = try c.decode(Int.self, forKey: .minute)
            let weekdays = try c.decodeIfPresent([Int].self, forKey: .weekdays) ?? []
            self = .dailyAt(hour: hour, minute: minute, weekdays: Set(weekdays))
        }
    }

    /// Next fire time strictly after `reference`, or `nil` if unsatisfiable.
    public func nextRunDate(after reference: Date, calendar: Calendar = .current) -> Date? {
        switch self {
        case .interval(let seconds):
            guard seconds > 0 else { return nil }
            return reference.addingTimeInterval(TimeInterval(seconds))
        case .dailyAt(let hour, let minute, let weekdays):
            var match = DateComponents()
            match.hour = hour
            match.minute = minute
            match.second = 0
            guard var candidate = calendar.nextDate(
                after: reference, matching: match, matchingPolicy: .nextTime
            ) else { return nil }
            guard !weekdays.isEmpty else { return candidate }
            // Advance day-by-day until the weekday matches (bounded to a week).
            var attempts = 0
            while !weekdays.contains(calendar.component(.weekday, from: candidate)) {
                guard let next = calendar.nextDate(
                    after: candidate, matching: match, matchingPolicy: .nextTime
                ) else { return nil }
                candidate = next
                attempts += 1
                if attempts > 7 { return nil }
            }
            return candidate
        }
    }
}
