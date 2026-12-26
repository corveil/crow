import CrowCore
import Foundation

/// This machine's view of the shared jobs (CROW-1607, ADR 0036).
///
/// Holds what the last fetch of the shared jobs repo saw, so the scheduler's
/// 30 s tick and `crow job list` never wait on the network. `refresh()` runs on
/// its own slower poll and after every edit. Edits (`update`) and claims
/// (`claim`) go straight to the store, which makes them compare-and-swap.
///
/// The store is rebuilt whenever `AppConfig.sharedJobs` changes, so setting or
/// clearing the shared repo takes effect on the next refresh with no restart.
@MainActor
public final class SharedJobsService {
    /// What the last successful fetch (or, offline, the local mirror) saw.
    public private(set) var snapshot = SharedJobsSnapshot()
    /// When the last fetch succeeded.
    public private(set) var lastRefreshAt: Date?
    /// Why the last fetch failed, or `nil` after a success.
    public private(set) var lastError: String?

    private let devRoot: String
    private let settingsProvider: () -> SharedJobsSettings?
    private let storeFactory: (SharedJobsSettings, String) -> any SharedJobStore
    private var store: (any SharedJobStore)?
    private var storeSettings: SharedJobsSettings?
    /// Bumped whenever the store is rebuilt, so a result that arrives after the
    /// operator switched repos is dropped.
    private var generation = 0

    public init(
        devRoot: String,
        settingsProvider: @escaping () -> SharedJobsSettings?,
        storeFactory: @escaping (SharedJobsSettings, String) -> any SharedJobStore = { settings, devRoot in
            GitSharedJobStore(repoPath: settings.clonePath(devRoot: devRoot))
        }
    ) {
        self.devRoot = devRoot
        self.settingsProvider = settingsProvider
        self.storeFactory = storeFactory
    }

    /// The configured shared repo, or `nil` when this machine takes no part.
    public var settings: SharedJobsSettings? { settingsProvider() }

    /// Every shared definition, enabled or not.
    public var definitions: [JobConfig] { currentStore() == nil ? [] : snapshot.definitions }

    public func definition(id: UUID) -> JobConfig? {
        definitions.first { $0.id == id }
    }

    public func lastRun(for jobID: UUID) -> SharedJobRun? {
        snapshot.lastRun(for: jobID)
    }

    /// This machine's log of shared runs (crow#1980). Nil where no scheduler
    /// runs them.
    public var runLog: SharedJobRunLog?

    /// `job`'s failures in a row on this machine (see ``JobConfig/failing``).
    public func failing(_ job: JobConfig) -> JobFailureStreak? { runLog?.failing(job) }

    /// Fetch the latest definitions and claims. On failure keep what we had,
    /// falling back to the local mirror so an offline machine still lists them.
    public func refresh() async {
        guard let store = currentStore() else { return }
        let gen = generation
        do {
            let fresh = try await store.load()
            guard gen == generation else { return }
            snapshot = fresh
            lastRefreshAt = Date()
            lastError = nil
        } catch {
            guard gen == generation else { return }
            lastError = error.localizedDescription
            if lastRefreshAt == nil, let local = try? await store.loadLocal(), gen == generation {
                snapshot = local
            }
        }
    }

    /// Change the shared definitions. Throws when the repo isn't set up or
    /// can't be reached: a shared edit is never saved only locally.
    @discardableResult
    public func update(_ change: @escaping @Sendable ([JobConfig]) throws -> [JobConfig]) async throws -> [JobConfig] {
        guard let store = currentStore() else { throw SharedJobStoreError.notConfigured }
        let gen = generation
        let published = try await store.update(change)
        if gen == generation { snapshot.definitions = published }
        return published
    }

    /// Try to claim `period` of `job` for this machine. A claim the last fetch
    /// already saw settles it without a push.
    public func claim(job: JobConfig, period: SharedJobPeriod, at date: Date) async -> SharedJobClaimResult {
        if let holder = snapshot.run(for: job.id, period: period.key) { return .lost(holder) }
        guard let store = currentStore() else { return .unreachable("shared jobs are not set up") }
        let gen = generation
        let result = await store.claim(jobID: job.id, jobName: job.name, period: period.key, at: date)
        if gen == generation {
            switch result {
            case .won(let run), .lost(.some(let run)):
                if snapshot.run(for: run.jobID, period: run.period) == nil { snapshot.runs.append(run) }
            case .lost(.none), .unreachable:
                break
            }
        }
        return result
    }

    /// The configured store's remote, for operators to compare across machines.
    public func remoteDescription() async -> String? {
        guard let store = currentStore() else { return nil }
        return await store.remoteDescription()
    }

    /// A job's saved state (#1709), fetched from the store. Throws when the
    /// repo isn't set up or can't be reached.
    public func loadState(jobID: UUID) async throws -> SharedJobState? {
        guard let store = currentStore() else { throw SharedJobStoreError.notConfigured }
        return try await store.loadState(jobID: jobID)
    }

    /// Save a job's state over `expected`, the version its run restored.
    @discardableResult
    public func saveState(
        jobID: UUID, jobName: String, files: [String: Data], expected: String?
    ) async throws -> String {
        guard let store = currentStore() else { throw SharedJobStoreError.notConfigured }
        return try await store.saveState(jobID: jobID, jobName: jobName, files: files, expected: expected)
    }

    private func currentStore() -> (any SharedJobStore)? {
        let settings = settingsProvider()
        if settings != storeSettings {
            storeSettings = settings
            store = settings.map { storeFactory($0, devRoot) }
            generation += 1
            snapshot = SharedJobsSnapshot()
            lastRefreshAt = nil
            lastError = nil
        }
        return store
    }
}
