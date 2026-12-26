import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

// Shared jobs over RPC (CROW-1607, ADR 0036).
//
// The `job-*` handlers in `LifecycleRPCHandlers` route a shared job's id here;
// the verbs that only exist for shared jobs (`job-share`, `job-unshare`,
// `job-shared-repo-get`, `job-shared-repo-set`) are registered by
// `makeSharedJobHandlers`. Every shared edit is published to the shared repo
// before it is reported, and fails if the repo can't be reached: a shared edit
// is never saved only on this machine.

/// The shared jobs this daemon knows, as RPC JSON.
@MainActor
func sharedJobsJSON(_ service: SharedJobsService?) -> [JSONValue] {
    guard let service else { return [] }
    return service.definitions.map {
        JobRPC.sharedJobJSON($0, lastRun: service.lastRun(for: $0.id), failing: service.failing($0))
    }
}

/// One shared job's JSON, or `nil` when `id` isn't a shared job here.
@MainActor
func sharedJobJSON(_ service: SharedJobsService?, id: UUID) -> JSONValue? {
    guard let service, let job = service.definition(id: id) else { return nil }
    return JobRPC.sharedJobJSON(job, lastRun: service.lastRun(for: id), failing: service.failing(job))
}

/// Whether `id` names a shared job on this machine.
@MainActor
func isSharedJob(_ service: SharedJobsService?, id: UUID) -> Bool {
    service?.definition(id: id) != nil
}

/// Every job name in use, local and shared. Names are unique across both, so
/// sharing or unsharing a job can never collide.
@MainActor
func sharedJobNames(_ service: SharedJobsService?) -> [String] {
    service?.definitions.map(\.name) ?? []
}

/// Apply `edit` to shared job `id` and publish it. Returns the job's JSON.
func editSharedJob(
    _ service: SharedJobsService,
    id: UUID,
    edit: @escaping @Sendable (inout JobConfig, [JobConfig]) throws -> Void
) async throws -> [String: JSONValue] {
    let published = try await service.update { jobs in
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else {
            throw RPCError.applicationError("Job not found")
        }
        var jobs = jobs
        var job = jobs[idx]
        try edit(&job, jobs)
        jobs[idx] = job
        return jobs
    }
    guard let job = published.first(where: { $0.id == id }) else {
        throw RPCError.applicationError("Job not found")
    }
    let (lastRun, failing) = await (service.lastRun(for: id), service.failing(job))
    return ["job": JobRPC.sharedJobJSON(job, lastRun: lastRun, failing: failing)]
}

func makeSharedJobHandlers(
    sharedJobs: SharedJobsService?,
    devRoot: String
) -> [String: CommandRouter.Handler] {
    @Sendable func requireService() throws -> SharedJobsService {
        guard let sharedJobs else {
            throw DaemonRPCError.applicationError("Shared jobs are not available on this daemon")
        }
        return sharedJobs
    }

    return [
        // Move a local job into the shared repo. Published first, then removed
        // from `config.json`, so a failed publish changes nothing. Its periods
        // count from the moment it is shared (`SharedJobsDocument.publish`), so
        // a job that already ran today here waits for its next scheduled time:
        // no machine runs it again on the spot, and there is no window between
        // publishing and claiming for a scheduler tick to fall into.
        "job-share": { params in
            try await mapRPCError {
                let service = try requireService()
                let id = try sharedJobIDParam(params)
                let timeZone = try JobRPC.decodeTimeZone(params["time_zone"])
                guard await service.settings != nil else { throw SharedJobStoreError.notConfigured }
                let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
                guard let local = config.jobs.first(where: { $0.id == id }) else {
                    if await isSharedJob(service, id: id) {
                        throw RPCError.invalidParams("Job is already shared")
                    }
                    throw RPCError.applicationError("Job not found")
                }
                // A job that targets an existing Manager stays on the machine
                // whose Manager it runs in (CROW-1606). One that opens a fresh
                // Manager each run can go anywhere (#1709).
                guard local.target.canBeShared else { throw RPCError.invalidParams(sharedManagerJobRefusal) }
                var job = local
                job.shared = true
                job.timeZone = timeZone ?? local.timeZone ?? TimeZone.current.identifier
                let shared = job
                try await service.update { jobs in
                    if let error = JobConfig.validateName(shared.name, existingNames: jobs.map(\.name)) {
                        throw RPCError.invalidParams(error + " among shared jobs")
                    }
                    return jobs + [shared]
                }
                try mutateConfig(devRoot: devRoot) { config in
                    config.jobs.removeAll { $0.id == id }
                }
                guard let json = await sharedJobJSON(service, id: id) else {
                    throw RPCError.applicationError("Job not found")
                }
                return ["job": json]
            }
        },

        // Take a shared job back to this machine only. It leaves the shared
        // repo (every other machine stops seeing it on its next refresh) and
        // becomes a local job here, with its last claim as `lastRunAt` so it
        // doesn't fire again straight away.
        "job-unshare": { params in
            try await mapRPCError {
                let service = try requireService()
                let id = try sharedJobIDParam(params)
                guard let job = await service.definition(id: id) else {
                    throw RPCError.applicationError("Job not found")
                }
                let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
                if let error = JobConfig.validateName(job.name, existingNames: config.jobs.map(\.name)) {
                    throw RPCError.invalidParams(error + " on this machine")
                }
                let lastRun = await service.lastRun(for: id)
                try await service.update { jobs in jobs.filter { $0.id != id } }
                var local = job
                local.shared = false
                local.lastRunAt = lastRun?.claimedAt
                local.sharedRecord = nil
                let saved = local
                try mutateConfig(devRoot: devRoot) { config in
                    config.jobs.removeAll { $0.id == id }
                    config.jobs.append(saved)
                }
                return ["job": JobRPC.jobJSON(saved)]
            }
        },

        "job-shared-repo-get": { _ in
            let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
            guard let settings = config.sharedJobs else {
                return ["configured": .bool(false)]
            }
            let path = settings.clonePath(devRoot: devRoot)
            let cloned = FileManager.default.fileExists(
                atPath: (path as NSString).appendingPathComponent(".git"))
            var remoteURL: String?
            if cloned { remoteURL = await sharedJobs?.remoteDescription() }
            let status = await MainActor.run { () -> (Date?, String?, Int) in
                (sharedJobs?.lastRefreshAt, sharedJobs?.lastError, sharedJobs?.definitions.count ?? 0)
            }
            var result: [String: JSONValue] = [
                "configured": .bool(true),
                "workspace": .string(settings.workspace),
                "repo": .string(settings.repo),
                "path": .string(path),
                "cloned": .bool(cloned),
                // Each machine uses its own clone's origin: operators compare
                // this to be sure they share one store, not a fork each.
                "remote_url": remoteURL.map { .string($0) } ?? .null,
                "jobs": .int(status.2),
                "last_refresh_at": status.0.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
                "error": status.1.map { .string($0) } ?? .null,
            ]
            if !cloned {
                result["error"] = .string(SharedJobStoreError.repoMissing(path).localizedDescription)
            }
            return result
        },

        // Point this machine at a shared jobs repo, or `clear: true` to stop
        // taking part. Every operator sets the same repo. The new repo is
        // fetched before this returns, so `crow job list` shows its jobs.
        "job-shared-repo-set": { params in
            try await mapRPCError {
                let clear = params["clear"]?.boolValue ?? false
                let settings: SharedJobsSettings?
                if clear {
                    settings = nil
                } else {
                    guard let workspace = params["workspace"]?.stringValue, !workspace.isEmpty else {
                        throw RPCError.invalidParams("workspace required")
                    }
                    let repo = try JobRPC.validateRepoSlug(params["repo"]?.stringValue ?? "")
                    settings = SharedJobsSettings(workspace: workspace, repo: repo)
                }
                try mutateConfig(devRoot: devRoot) { config in
                    if let settings, !config.workspaces.contains(where: { $0.name == settings.workspace }) {
                        throw RPCError.invalidParams("Unknown workspace '\(settings.workspace)'")
                    }
                    config.sharedJobs = settings
                }
                await sharedJobs?.refresh()
                let error = await MainActor.run { sharedJobs?.lastError }
                var result: [String: JSONValue] = ["configured": .bool(settings != nil)]
                if let settings {
                    result["workspace"] = .string(settings.workspace)
                    result["repo"] = .string(settings.repo)
                    result["path"] = .string(settings.clonePath(devRoot: devRoot))
                }
                result["error"] = error.map { .string($0) } ?? .null
                return result
            }
        },
    ]
}

private func sharedJobIDParam(_ params: [String: JSONValue]) throws -> UUID {
    guard let idStr = params["job_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
        throw RPCError.invalidParams("job_id required (UUID)")
    }
    return id
}
