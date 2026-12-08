import Foundation

// Shared jobs (CROW-1607, ADR 0036): one job definition every participating
// machine sees, fired by exactly one of them per period. The definitions and the
// per-period claims live as refs in a git repo the operators share; the pure
// pieces that every machine must compute identically live here.

/// Where this machine's shared jobs live: the local clone of a repo every
/// participating operator can push to. Crow reads and writes that clone's
/// `origin`. Stored as `AppConfig.sharedJobs`.
public struct SharedJobsSettings: Codable, Sendable, Equatable {
    /// Workspace whose folder holds the clone (`{devRoot}/{workspace}/{repoFolder}`).
    public var workspace: String
    /// The repo as an `owner/repo` slug; its last component is the clone's folder.
    public var repo: String

    public init(workspace: String, repo: String) {
        self.workspace = workspace
        self.repo = repo
    }

    /// The clone's path under `devRoot`, laid out like a job's repo.
    public func clonePath(devRoot: String) -> String {
        let folder = repo.split(separator: "/").last.map(String.init) ?? repo
        return ((devRoot as NSString).appendingPathComponent(workspace) as NSString)
            .appendingPathComponent(folder)
    }
}

/// The ref names a shared jobs repo uses. Outside `refs/heads` and `refs/tags`
/// on purpose: no branch-list entry, no push-triggered CI, no tag-triggered
/// release, and no branch protection to fight (ADR 0036).
public enum SharedJobRefs {
    /// The commit whose tree holds `jobs.json`, the shared definitions.
    public static let definitions = "refs/crow/jobs"
    /// Every claim ref lives under this prefix.
    public static let runsPrefix = "refs/crow/runs/"
    /// Where a fetch mirrors `refs/crow/*` locally. A separate top-level
    /// namespace so a fetch can never overwrite what it mirrors.
    public static let localMirrorPrefix = "refs/crow-remote/"
    /// The file in the definitions commit's tree.
    public static let definitionsFile = "jobs.json"

    /// The claim ref for one job's period, e.g.
    /// `refs/crow/runs/5f0c…/d2026-12-08`.
    public static func run(jobID: UUID, period: String) -> String {
        runsPrefix + jobID.uuidString.lowercased() + "/" + period
    }

    /// The local mirror of a remote `refs/crow/…` ref.
    public static func mirror(of ref: String) -> String {
        precondition(ref.hasPrefix("refs/crow/"))
        return localMirrorPrefix + ref.dropFirst("refs/crow/".count)
    }

    /// Split a claim ref (remote or mirrored) into its job id and period.
    public static func parseRun(_ ref: String) -> (jobID: UUID, period: String)? {
        let tail: Substring
        if ref.hasPrefix(runsPrefix) {
            tail = ref.dropFirst(runsPrefix.count)
        } else if ref.hasPrefix(localMirrorPrefix + "runs/") {
            tail = ref.dropFirst((localMirrorPrefix + "runs/").count)
        } else {
            return nil
        }
        let parts = tail.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])), !parts[1].isEmpty else {
            return nil
        }
        return (id, String(parts[1]))
    }
}

/// One period of a shared job: the window from one scheduled fire to the next.
/// Both machines derive the same `key` from the definition alone, so it can
/// name the claim ref (ADR 0036 §Shared mechanics).
public struct SharedJobPeriod: Equatable, Sendable {
    /// `d2026-12-08` for a `dailyAt` job (the fire's date in the job's zone),
    /// `i<n>` for an `interval` job (whole intervals since `createdAt`).
    public let key: String
    /// The scheduled fire that opened this period.
    public let start: Date

    public init(key: String, start: Date) {
        self.key = key
        self.start = start
    }

    /// The period `now` falls in, or `nil` when no fire has happened since the
    /// job was created (or the schedule can't be satisfied).
    ///
    /// A period opens only at a fire strictly after `createdAt`, matching a
    /// local job's `nextRunDate(after: createdAt)` baseline: sharing or creating
    /// a job never fires it on the spot.
    ///
    /// A `dailyAt` key is the date, not the instant, so moving the time from
    /// 09:00 to 09:30 doesn't open a second period that day.
    public static func current(for job: JobConfig, at now: Date, calendar: Calendar = .current) -> SharedJobPeriod? {
        switch job.schedule {
        case .interval(let seconds):
            guard seconds > 0 else { return nil }
            let elapsed = now.timeIntervalSince(job.createdAt)
            guard elapsed >= Double(seconds) else { return nil }
            let n = Int((elapsed / Double(seconds)).rounded(.down))
            return SharedJobPeriod(
                key: "i\(n)",
                start: job.createdAt.addingTimeInterval(Double(n) * Double(seconds)))
        case .dailyAt:
            let cal = job.scheduleCalendar(calendar)
            // Weekday sets repeat weekly, so the latest fire is at most a week
            // back; eight days covers DST shifts.
            var cursor = max(job.createdAt, now.addingTimeInterval(-8 * 86_400))
            var latest: Date?
            while let next = job.schedule.nextRunDate(after: cursor, calendar: cal), next <= now {
                latest = next
                cursor = next
            }
            guard let start = latest else { return nil }
            let c = cal.dateComponents([.year, .month, .day], from: start)
            guard let y = c.year, let m = c.month, let d = c.day else { return nil }
            return SharedJobPeriod(key: String(format: "d%04d-%02d-%02d", y, m, d), start: start)
        }
    }

    /// When the next period opens after `now`, for display.
    public static func nextStart(for job: JobConfig, after now: Date, calendar: Calendar = .current) -> Date? {
        switch job.schedule {
        case .interval(let seconds):
            guard seconds > 0 else { return nil }
            let elapsed = max(0, now.timeIntervalSince(job.createdAt))
            let n = Int((elapsed / Double(seconds)).rounded(.down)) + 1
            return job.createdAt.addingTimeInterval(Double(n) * Double(seconds))
        case .dailyAt:
            return job.nextRunDate(after: max(now, job.createdAt), calendar: calendar)
        }
    }

    /// Whether period key `a` is older than `b`. Interval keys compare by
    /// number; date keys compare as text, which is chronological. A job whose
    /// schedule changed type falls back to text order.
    public static func isOlder(_ a: String, than b: String) -> Bool {
        if a.hasPrefix("i"), b.hasPrefix("i"), let x = Int(a.dropFirst()), let y = Int(b.dropFirst()) {
            return x < y
        }
        return a < b
    }
}

/// One claimed period of a shared job: who won it, on which machine, and when.
/// It is the commit message of the claim ref, so "last run by X at T" is the
/// newest claim for a job.
public struct SharedJobRun: Codable, Sendable, Equatable {
    public var jobID: UUID
    public var period: String
    /// The claiming machine's host name.
    public var machine: String
    /// The claiming operator's git `user.name`, else their login name.
    public var operatorName: String
    public var claimedAt: Date

    public init(jobID: UUID, period: String, machine: String, operatorName: String, claimedAt: Date) {
        self.jobID = jobID
        self.period = period
        self.machine = machine
        self.operatorName = operatorName
        self.claimedAt = claimedAt
    }

    /// The claim commit's message: a subject, then one trailer per field.
    public func commitMessage(jobName: String) -> String {
        """
        crow: claim \(jobName) \(period)

        Crow-Job: \(jobID.uuidString.lowercased())
        Crow-Period: \(period)
        Crow-Machine: \(Self.oneLine(machine))
        Crow-Operator: \(Self.oneLine(operatorName))
        Crow-Claimed-At: \(Self.iso8601.string(from: claimedAt))
        """
    }

    /// Read a claim back from its commit message. `nil` when a trailer is
    /// missing, so a hand-made ref under `refs/crow/runs/` can't pose as a run.
    public static func parse(commitMessage: String) -> SharedJobRun? {
        var fields: [String: String] = [:]
        for line in commitMessage.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key.hasPrefix("Crow-") { fields[key] = value }
        }
        guard let idString = fields["Crow-Job"], let id = UUID(uuidString: idString),
              let period = fields["Crow-Period"], !period.isEmpty,
              let machine = fields["Crow-Machine"],
              let operatorName = fields["Crow-Operator"],
              let at = fields["Crow-Claimed-At"].flatMap({ iso8601.date(from: $0) }) else {
            return nil
        }
        return SharedJobRun(jobID: id, period: period, machine: machine, operatorName: operatorName, claimedAt: at)
    }

    private static func oneLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
    }

    private static var iso8601: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }
}

/// The `jobs.json` file in the shared definitions commit.
public enum SharedJobsDocument {
    private struct Envelope: Codable {
        var version: Int
        var jobs: [JobConfig]
    }

    /// Encode definitions as stable, diffable JSON: sorted by name then id,
    /// sorted keys, ISO dates, no runtime `lastRunAt`, `shared` always true.
    public static func encode(_ jobs: [JobConfig]) throws -> Data {
        let normalized = jobs.map(normalize).sorted {
            ($0.name.lowercased(), $0.id.uuidString) < ($1.name.lowercased(), $1.id.uuidString)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(Envelope(version: 1, jobs: normalized))
        data.append(0x0A)
        return data
    }

    public static func decode(_ data: Data) throws -> [JobConfig] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Envelope.self, from: data).jobs.map(normalize)
    }

    /// A definition as the shared store holds it.
    public static func normalize(_ job: JobConfig) -> JobConfig {
        var job = job
        job.shared = true
        job.lastRunAt = nil
        // ISO 8601 keeps whole seconds; trim here so a round trip compares equal.
        job.createdAt = Date(timeIntervalSince1970: job.createdAt.timeIntervalSince1970.rounded(.down))
        return job
    }
}
