import CrowCore
import CrowIPC
import Foundation

/// Pure decode/encode helpers for the `job-*` RPC handlers (CROW-604).
///
/// Kept out of the router so the param validation and response shapes are
/// unit-testable without a socket (same pattern as `JobScheduler.finishDecision`).
public enum JobRPC {
    /// Decode the canonical `JobSchedule` JSON (`{"type":"interval",...}` /
    /// `{"type":"dailyAt",...}`) and range-check it.
    ///
    /// - Throws: `RPCError.invalidParams` on a malformed shape or out-of-range
    ///   values (seconds < 1, hour ∉ 0–23, minute ∉ 0–59, weekdays ⊄ 1–7).
    public static func decodeSchedule(_ value: JSONValue) throws -> JobSchedule {
        let schedule: JobSchedule
        do {
            let data = try JSONEncoder().encode(value)
            schedule = try JSONDecoder().decode(JobSchedule.self, from: data)
        } catch {
            throw RPCError.invalidParams(
                "Malformed schedule. Expected {\"type\":\"interval\",\"seconds\":N} or {\"type\":\"dailyAt\",\"hour\":H,\"minute\":M,\"weekdays\":[1-7]}"
            )
        }
        switch schedule {
        case .interval(let seconds):
            guard seconds >= 1 else {
                throw RPCError.invalidParams("Schedule interval must be at least 1 second")
            }
        case .dailyAt(let hour, let minute, let weekdays):
            guard (0...23).contains(hour), (0...59).contains(minute) else {
                throw RPCError.invalidParams("Schedule time out of range (hour 0-23, minute 0-59)")
            }
            guard weekdays.allSatisfy({ (1...7).contains($0) }) else {
                throw RPCError.invalidParams("Schedule weekdays must be 1-7 (1 = Sunday)")
            }
        }
        return schedule
    }

    /// Extract and trim a job name, rejecting missing or whitespace-only
    /// values (the Settings UI validates the trimmed name; mirror that here
    /// so the CLI can't create a blank-named job).
    ///
    /// - Throws: `RPCError.invalidParams` when missing or blank after trimming.
    public static func decodeName(_ value: JSONValue?) throws -> String {
        guard let name = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            throw RPCError.invalidParams("Name is required")
        }
        return name
    }

    /// Validate and trim a repo slug. A job's `repo` must be an `owner/repo`
    /// slug (nested GitLab groups allowed); its last path component becomes an
    /// on-disk folder name, so path-like components (`.`, `..`, empty) are
    /// rejected to keep the checkout inside the workspace folder.
    ///
    /// - Throws: `RPCError.invalidParams` on a bare name or path-like slug.
    public static func validateRepoSlug(_ raw: String) throws -> String {
        let repo = raw.trimmingCharacters(in: .whitespaces)
        let components = repo.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count >= 2,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw RPCError.invalidParams(
                "repo must be an owner/repo slug (e.g. \"corveil/crow\"); components must not be empty, '.', or '..'"
            )
        }
        return repo
    }

    /// Resolve a `manager` param (`crow job add --manager`, CROW-1606) to a
    /// job target and the workspace the job records.
    ///
    /// - A UUID naming a Manager session targets that Manager. The job keeps
    ///   no workspace yet: each run records its Manager's (crow#1980).
    /// - A workspace name (case-insensitive) or workspace UUID targets a fresh
    ///   Manager in that workspace on each run.
    ///
    /// - Throws: `RPCError.invalidParams` when the value is blank or names
    ///   neither, or names the primary Manager while deterministic dispatch
    ///   locks it (crow#1805): such a job would type into it on every run.
    public static func resolveManagerTarget(
        _ raw: String, managerSessionIDs: Set<UUID>, config: AppConfig
    ) throws -> (target: JobTarget, workspace: String) {
        let ref = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty else {
            throw RPCError.invalidParams("manager must be a Manager session id or a workspace name")
        }
        if let id = UUID(uuidString: ref) {
            if managerSessionIDs.contains(id) {
                if PrimaryManagerLock.isPrimary(id), PrimaryManagerLock.isOn(config) {
                    throw RPCError.invalidParams(PrimaryManagerLock.message("A job that runs in the primary Manager"))
                }
                return (.manager(sessionID: id), "")
            }
            if let workspace = config.workspaces.first(where: { $0.id == id }) {
                return (.newManager, workspace.name)
            }
            throw RPCError.invalidParams(
                "No Manager session or workspace has id \(ref). `crow list-sessions` lists Managers (kind \"manager\").")
        }
        if let workspace = config.workspaces.first(where: { $0.name.lowercased() == ref.lowercased() }) {
            return (.newManager, workspace.name)
        }
        throw RPCError.invalidParams(
            "'\(ref)' is neither a Manager session id nor a configured workspace")
    }

    /// Extract a prompts array, requiring at least one non-empty prompt.
    ///
    /// - Throws: `RPCError.invalidParams` when missing, not an array of
    ///   strings, or all prompts are blank.
    public static func decodePrompts(_ value: JSONValue?) throws -> [String] {
        guard let items = value?.arrayValue else {
            throw RPCError.invalidParams("prompts must be an array of strings")
        }
        let prompts = items.compactMap(\.stringValue)
        guard prompts.count == items.count else {
            throw RPCError.invalidParams("prompts must be an array of strings")
        }
        guard prompts.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw RPCError.invalidParams("At least one non-empty prompt is required")
        }
        return prompts
    }

    /// The `agent_runtime` param of `job-add` / `job-edit` (crow#1633). Nil
    /// when absent: leave the job's runtime as it is. `default` (or null)
    /// is `.some(nil)`: follow `sdkRuntime.byKind.job`. `terminal` or `sdk`
    /// pins the job to that runtime.
    ///
    /// - Throws: `RPCError.invalidParams` for any other value.
    public static func decodeAgentRuntime(_ value: JSONValue?) throws -> AgentRuntime?? {
        guard let value else { return nil }
        if value == .null { return .some(nil) }
        let choices = "terminal, sdk or default"
        guard let raw = value.stringValue?.trimmingCharacters(in: .whitespaces).lowercased() else {
            throw RPCError.invalidParams("agent_runtime must be \(choices)")
        }
        if raw == "default" { return .some(nil) }
        guard let runtime = AgentRuntime(rawValue: raw) else {
            throw RPCError.invalidParams("agent_runtime must be \(choices), not '\(raw)'")
        }
        return .some(runtime)
    }

    /// Why `job` can't be saved with its runtime, or `nil` when it can. A
    /// Manager job runs on its Manager's runtime, so it can't be pinned to the
    /// SDK runtime itself (crow#1980). `terminal` keeps the Managers a job
    /// opens off it.
    public static func runtimeRefusal(_ job: JobConfig) -> String? {
        job.target.isManager && job.agentRuntime == .sdk ? managerSDKRefusal : nil
    }

    public static let managerSDKRefusal =
        "A Manager job runs on its Manager's runtime, so it can't be pinned to the SDK runtime. "
        + "Use agent_runtime default (--runtime default) and choose what new Managers use with "
        + "`crow agents set --manager-runtime sdk`."

    /// Validate an IANA time zone parameter (`"America/New_York"`).
    ///
    /// - Throws: `RPCError.invalidParams` when Foundation doesn't know it.
    public static func decodeTimeZone(_ value: JSONValue?) throws -> String? {
        guard let value else { return nil }
        guard let id = value.stringValue?.trimmingCharacters(in: .whitespaces), !id.isEmpty else {
            throw RPCError.invalidParams("time_zone must be an IANA time zone name, e.g. \"America/New_York\"")
        }
        if let error = JobConfig.validateTimeZone(id) { throw RPCError.invalidParams(error) }
        return id
    }

    /// A shared job's JSON (CROW-1607): the canonical job JSON with its last
    /// run read from the newest claim (`last_run_at`, `last_run_by`,
    /// `last_run_machine`, `last_run_period`) and `next_run_at` from its period
    /// schedule: the current period's start while it is still unclaimed, else
    /// when the next period opens.
    /// `failing` is this machine's (`SharedJobRunLog`).
    public static func sharedJobJSON(
        _ job: JobConfig, lastRun: SharedJobRun?, failing: JobFailureStreak? = nil, now: Date = Date()
    ) -> JSONValue {
        guard case .object(var object) = jobJSON(job) else { return jobJSON(job) }
        let iso = ISO8601DateFormatter()
        if let lastRun {
            object["last_run_at"] = .string(iso.string(from: lastRun.claimedAt))
            object["last_run_by"] = .string(lastRun.operatorName)
            object["last_run_machine"] = .string(lastRun.machine)
            object["last_run_period"] = .string(lastRun.period)
        }
        // Flattened like `last_run_*` rather than nested.
        object["shared_record"] = nil
        if let record = job.sharedRecord {
            object["edited_by"] = .string(record.editedBy)
            object["edited_on"] = .string(record.editedOn)
            object["edited_at"] = .string(iso.string(from: record.editedAt))
            object["periods_from"] = .string(iso.string(from: record.periodsFrom))
        }
        let next: Date?
        if let period = SharedJobPeriod.current(for: job, at: now), lastRun?.period != period.key {
            next = period.start
        } else {
            next = SharedJobPeriod.nextStart(for: job, after: now)
        }
        object["next_run_at"] = next.map { .string(iso.string(from: $0)) } ?? .null
        object["failing"] = failingJSON(failing)
        return .object(object)
    }

    /// Canonical job JSON for RPC responses: snake_case keys, ISO8601 dates,
    /// the model's own `schedule` encoding, plus a computed `next_run_at`
    /// (`null` when the schedule is unsatisfiable). `last_run_at` is omitted
    /// for a job that has never run, and `repo` for a Manager job, which has
    /// none. `target` is `repo`, `manager` (with `manager_session_id`) or
    /// `newManager`; `runs` is the run history, newest first (CROW-1606).
    /// `agent_runtime` is `terminal`, `sdk`, or null when the job follows
    /// `sdkRuntime.byKind.job` (crow#1633). `failing` is null until the job
    /// has failed twice in a row (crow#1980).
    public static func jobJSON(_ job: JobConfig) -> JSONValue {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        guard let data = try? encoder.encode(job),
              var object = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue else {
            return .object(["id": .string(job.id.uuidString)])
        }
        if let next = job.nextRunDate(after: job.lastRunAt ?? job.createdAt) {
            object["next_run_at"] = .string(ISO8601DateFormatter().string(from: next))
        } else {
            object["next_run_at"] = .null
        }
        // Always present, so a reader can tell "follows the default" (null)
        // from a key it doesn't know.
        object["agent_runtime"] = job.agentRuntime.map { .string($0.rawValue) } ?? .null
        object["failing"] = failingJSON(job.failing)
        return .object(object)
    }

    /// A job's failures in a row (crow#1980): `failures`, `since`, `error`,
    /// `session_id`, and `retrying` when it is retried every tick, so the
    /// count says only that it failed more than once. Null when it isn't
    /// failing.
    static func failingJSON(_ streak: JobFailureStreak?) -> JSONValue {
        guard let streak else { return .null }
        return .object([
            "failures": .int(streak.count),
            "since": .string(ISO8601DateFormatter().string(from: streak.since)),
            "error": streak.error.map { .string($0) } ?? .null,
            "session_id": streak.sessionID.map { .string($0.uuidString) } ?? .null,
            "retrying": .bool(streak.repeated),
        ])
    }

    /// `list-sessions`' `failing_jobs` (crow#1980), what the Inbox shows: each
    /// failing job's `failing` fields with its `job_id`, `name` and `shared`.
    public static func failingJobsJSON(_ jobs: [(job: JobConfig, streak: JobFailureStreak)]) -> JSONValue {
        .array(jobs.map { job, streak in
            var object = failingJSON(streak).objectValue ?? [:]
            object["job_id"] = .string(job.id.uuidString)
            object["name"] = .string(job.name)
            object["shared"] = .bool(job.shared)
            return .object(object)
        })
    }
}
