import Foundation
import CrowCore
import CrowPersistence
import CrowTerminal

/// Drives scheduled jobs (CROW-317).
///
/// Ticks on a `Timer` (like `IssueTracker`) and, for each enabled job that is
/// due, runs it according to its `target`:
/// - `.repo`: asks `SessionService.runJob` to spin up a worktree + session +
///   agent terminal in the job's scoped repo. The first prompt is dispatched
///   by the terminal-readiness machine on launch; any remaining prompts are
///   delivered here once the terminal reports `.agentLaunched`, spaced by a
///   fixed gap.
/// - `.manager` / `.newManager` (CROW-1606): hands off to `ManagerJobRunner`,
///   which sends the prompts to a Manager, in its terminal or on the SDK
///   runtime (crow#1980) — no repo, worktree or branch.
///   A shared `.newManager` run restores the job's state before its Manager
///   opens and saves it once the run ends (#1709).
///
/// A repo job's run uses the SDK runtime (crow#1633) when the global flag is
/// on, the job (or `sdkRuntime.byKind.job`) says `sdk`, and the job agent is
/// Claude Code (`runRuntime`). Its session has no terminal, and
/// `SDKJobRunner` sends the prompts one turn each and completes it from the
/// runtime's turns.
///
/// Job config (including `lastRunAt` and the run history) lives in
/// `AppConfig`; this class reads it through `jobsProvider`/`devRootProvider`
/// closures and reports each run back via `onJobRun` so the daemon can
/// persist it. Keeping the canonical config there avoids a second source of
/// truth.
@MainActor
public final class JobScheduler {
    private let appState: AppState
    private let sessionService: SessionService
    private var timer: Timer?

    /// How often to evaluate jobs. A job fires within one tick of becoming due.
    private let tickInterval: TimeInterval = 30
    /// Gap between consecutive prompt sends after Claude has launched.
    var promptGap: TimeInterval = 20
    /// Max polls (× 5s) to wait for `.agentLaunched` before giving up on the
    /// follow-up prompts for a run.
    private let maxLaunchWaitPolls = 60

    /// Grace period after the final prompt is delivered before a run is eligible
    /// to auto-complete. Prevents catching a stale top-level `.done` from an
    /// earlier prompt before the agent has picked up the last one (CROW-561).
    var finishSettleDelay: TimeInterval = 20
    /// Safety cap: stop watching a run for completion after this long so a
    /// blocked/erroring run doesn't linger in memory forever (CROW-561).
    private let maxWatchDuration: TimeInterval = 12 * 3600

    /// Jobs currently being created — guards against a long worktree creation
    /// double-firing on the next tick before `lastRunAt` is persisted.
    private var inFlight: Set<UUID> = []

    /// A job run being watched so its session auto-completes once the agent
    /// finishes successfully (CROW-561).
    private struct RunWatch {
        let terminalID: UUID
        let startedAt: Date
        /// Set once the *last* prompt has been delivered; until then the run is
        /// not yet eligible to be judged finished.
        var promptsDeliveredAt: Date?
    }

    /// Active job runs, keyed by session id, awaiting successful-finish detection.
    /// In-memory only: an app relaunch mid-run drops the watch, reverting that run
    /// to the pre-CROW-561 "linger until manually completed" behavior.
    private var watchedRuns: [UUID: RunWatch] = [:]

    /// Terminal runs whose next prompt goes out after `promptGap`. What is left
    /// to send is on the session (`Session.jobPromptsToSend`).
    private var delivering: Set<UUID> = []
    /// Types a prompt into a run's terminal, or throws when tmux can't. Tests
    /// swap in a recorder.
    var sendPrompt: (SessionTerminal, String) throws -> Void = { try TerminalRouter.deliver($0, text: $1) }
    /// What runs in each pane now, to tell the agent from a shell.
    var paneCommands: () -> [UUID: String]? = { TerminalRouter.paneCurrentCommands() }

    /// Reads the current job list (from AppDelegate's `appConfig`).
    public var jobsProvider: () -> [JobConfig] = { [] }
    /// Reads the configured dev root.
    public var devRootProvider: () -> String? = { nil }
    /// Reports a run so the daemon can persist it (CROW-1606): the record
    /// joins the job's `runs`, and `lastRunAt` moves to `record.at` when the
    /// flag is true. A repo run advances the schedule only once it launched,
    /// as before; a scheduled Manager run advances it whatever happened, so
    /// each scheduled slot gets one attempt and one record. Not called for
    /// shared jobs: their last run is the claim (ADR 0036), and how it went on
    /// this machine is in `sharedRuns`.
    public var onJobRun: (_ jobID: UUID, _ record: JobRunRecord, _ advancesSchedule: Bool) -> Void = { _, _, _ in }
    /// Reports how a local job's SDK run ended (crow#1980), so the daemon can
    /// write it into the run's record (`[JobRunRecord].end`).
    public var onJobRunEnded: (_ jobID: UUID, _ startedAt: Date, _ sessionID: UUID, _ end: JobRunEnd) -> Void
        = { _, _, _, _ in }
    /// Reports the workspace of the Manager a `.manager` job just ran in, when
    /// the job doesn't have it yet (crow#1980): where a later run opens another
    /// Manager once this one is gone.
    public var onManagerWorkspace: (_ jobID: UUID, _ workspace: String) -> Void = { _, _ in }
    /// Reports that a run opened `new` in place of the Manager `gone`, which no
    /// longer exists (crow#1980): every job aimed at `gone` moves to `new`.
    public var onManagerReplaced: (_ gone: UUID, _ new: UUID, _ workspace: String) -> Void = { _, _, _ in }
    /// Shared jobs' runs on this machine.
    public let sharedRuns: SharedJobRunLog

    /// Shared jobs (CROW-1607, ADR 0036). `nil` when this process takes no part.
    public var sharedJobs: SharedJobsService?
    /// Whether this machine can run a job at all, e.g. its workspace is
    /// configured here. A machine that can't run a shared job must not claim
    /// its period, or the period would be spent on a launch that can't work.
    public var canRunProvider: (JobConfig) -> Bool = { _ in true }
    /// Creates the worktree, session and agent terminal for a run, on the
    /// runtime given, with the job agent the runtime was chosen for (crow#1875).
    /// Defaults to `SessionService.runJob`; tests swap in a stub.
    public var launchJob: (JobConfig, String, AgentRuntime, AgentKind) async -> JobLaunch?

    /// The SDK runtime settings (`AppConfig.sdkRuntime`), read at each run.
    public var sdkRuntimeProvider: () -> SDKRuntimeSettings = { SDKRuntimeSettings() }
    /// This host's runtime check, read at each run for the runtime the job
    /// wants and its agent: a Codex job takes the SDK only when it says Codex
    /// starts here (crow#1875). Defaults to the session service's
    /// (``SessionService/sdkHost(forDefault:agent:)``), which waits for
    /// crowd's first check when a Codex job wants the SDK before it answered.
    public var sdkHostProvider: (AgentRuntime, AgentKind) async -> AgentRuntimeStatus? = { _, _ in nil }
    /// Drives SDK job runs (crow#1633). Nil where crowd runs no SDK runtime
    /// or has no event store: every run is a terminal run then.
    public var sdkJobs: SDKJobRunner? {
        didSet {
            sdkJobs?.onRunEnded = { [weak self] sessionID, end in self?.endRun(inSession: sessionID, end) }
        }
    }

    /// The period this process last settled for each shared job (won or lost),
    /// so a tick doesn't push again for a period that is already held. In
    /// memory only: after a restart the claim ref itself says the period is
    /// held, and the push is refused.
    private var settledPeriods: [UUID: String] = [:]
    /// No claim attempt for a shared job before this time. Set after the store
    /// was unreachable, so an offline machine doesn't push every tick.
    private var claimRetryAfter: [UUID: Date] = [:]
    var claimRetryDelay: TimeInterval = 120
    /// Whether this process has picked up the runs a previous crowd left
    /// unfinished: SDK Manager runs (crow#1980), and the saves of shared ones
    /// (#1709). Done once, on the first tick.
    private var resumedInterruptedRuns = false

    /// Runs `.manager` / `.newManager` jobs (CROW-1606).
    let managerJobs: ManagerJobRunner

    public init(appState: AppState, sessionService: SessionService, managerIO: ManagerJobIO? = nil) {
        self.appState = appState
        self.sessionService = sessionService
        self.sharedRuns = SharedJobRunLog(
            url: sessionService.store.storeURL.deletingLastPathComponent()
                .appendingPathComponent("shared-job-runs.json"))
        self.launchJob = { [unowned sessionService] job, devRoot, runtime, agent in
            await sessionService.runJob(job, devRoot: devRoot, runtime: runtime, agent: agent)
        }
        self.sdkHostProvider = { [unowned sessionService] wanted, agent in
            await sessionService.sdkHost(forDefault: wanted, agent: agent)
        }
        self.managerJobs = ManagerJobRunner(
            appState: appState,
            io: managerIO ?? .live,
            createManager: { [unowned sessionService] name, cwd, prompt, workspaceID, sessionID, runtime in
                // Nil: the runtime new Managers use, picked by the host check
                // where that decides it (crow#1875).
                let host = runtime == nil
                    ? await sessionService.sdkHostForNewManager(
                        agentKind: sessionService.resolvedManagerAgentKind(nil))
                    : nil
                return sessionService.createManagerSession(
                    name: name, cwd: cwd, initialPrompt: prompt, workspaceID: workspaceID, runtime: runtime,
                    sessionID: sessionID, sdkHost: host)
            },
            // Beside crowd's store, out of the Manager's reach (#1709).
            recordsDirectory: sessionService.store.storeURL.deletingLastPathComponent()
                .appendingPathComponent("job-state-runs", isDirectory: true))
        // A later prompt of a sent Manager run that never went in: recorded,
        // without moving the schedule.
        managerJobs.onFollowUpNotSent = { [weak self] jobID, record in
            guard let self else { return }
            self.record(jobID, shared: self.isShared(jobID), record, advancesSchedule: false)
        }
        wireSDKManagerRuns()
        // A Manager run re-reads its job before every paste, so a job
        // deleted, retargeted or disabled while a run waits sends nothing.
        managerJobs.currentJob = { [weak self] id in
            self?.allJobs().first { $0.id == id }
        }
        // A shared fresh-Manager run's state lives in the shared repo (#1709).
        // Weak: a run saves its state long after it started.
        managerJobs.sharedJobs = { [weak self] in self?.sharedJobs }
    }

    /// `ManagerJobRunner`'s way to the SDK runtime (crow#1980).
    private func wireSDKManagerRuns() {
        managerJobs.sdk = { [weak self] in self?.sdkJobs }
        // Weak throughout: a run is followed long after it started.
        managerJobs.sendToSDK = { [weak sessionService] sessionID, text, messageID in
            guard let sessionService else { throw AgentInputError.noRoute("Crow is shutting down") }
            try await sessionService.deliverToSDKManager(
                sessionID: sessionID, text: text, origin: .scheduledJob, commandID: messageID)
        }
        managerJobs.awaitLaunch = { [weak sessionService] in
            await sessionService?.awaitManagerLaunch(sessionID: $0)
        }
        // What `createManagerSession` seeds, for a brief a restart cut short.
        managerJobs.brief = { [weak self] workspaceID, followUp in
            let devRoot = self?.devRootProvider()
            guard let workspace = devRoot.flatMap({ ConfigStore.loadConfig(devRoot: $0) })?
                .workspaces.first(where: { $0.id == workspaceID }) else { return followUp }
            return ManagerWorkspaceBrief.prompt(workspace: workspace, devRoot: devRoot, followUp: followUp)
        }
        managerJobs.onRunEnded = { [weak self] run, end in
            self?.endRun(run.jobID, shared: run.shared, startedAt: run.startedAt, sessionID: run.sessionID, end)
        }
        managerJobs.onRunResumed = { [weak self] run in
            guard let self, !self.hasRecord(of: run) else { return }
            // Recorded as when it went in, so its slot isn't run again.
            self.record(run.jobID, shared: run.shared, run.record, advancesSchedule: true)
        }
        managerJobs.onManagerReplaced = { [weak self] gone, new, workspace in
            self?.onManagerReplaced(gone, new, workspace)
        }
    }

    // MARK: - Run records

    private func isShared(_ jobID: UUID) -> Bool { sharedJobs?.definition(id: jobID) != nil }

    /// Record a run: a local job's in its own history, a shared one's in this
    /// machine's log.
    private func record(_ jobID: UUID, shared: Bool, _ record: JobRunRecord, advancesSchedule: Bool) {
        if shared {
            sharedRuns.record(jobID, record, retried: !advancesSchedule)
        } else {
            onJobRun(jobID, record, advancesSchedule)
        }
    }

    private func endRun(_ jobID: UUID, shared: Bool, startedAt: Date, sessionID: UUID, _ end: JobRunEnd) {
        if shared {
            sharedRuns.end(jobID, startedAt: startedAt, sessionID: sessionID, end)
        } else {
            onJobRunEnded(jobID, startedAt, sessionID, end)
        }
    }

    /// End the run a repo job started in `sessionID`, which has its own session.
    private func endRun(inSession sessionID: UUID, _ end: JobRunEnd) {
        for job in allJobs() {
            let runs = job.shared ? sharedRuns.runs(job.id) : job.runs
            guard let run = runs.first(where: { $0.running && $0.sessionID == sessionID }) else { continue }
            endRun(job.id, shared: job.shared, startedAt: run.at, sessionID: sessionID, end)
            return
        }
    }

    private func hasRecord(of run: ManagerSDKRun) -> Bool {
        let runs = run.shared ? sharedRuns.runs(run.jobID) : jobsProvider().first { $0.id == run.jobID }?.runs ?? []
        return runs.contains { $0.sessionID == run.sessionID && abs($0.at.timeIntervalSince(run.startedAt)) < 1 }
    }

    /// End the records of SDK runs nothing follows any more: crowd stopped
    /// between a run's end and writing it down. How they went isn't known, so
    /// they don't count as failures.
    private func endLostRuns(now: Date) {
        for job in allJobs() {
            for run in (job.shared ? sharedRuns.runs(job.id) : job.runs) where run.running {
                guard let sessionID = run.sessionID, !managerJobs.isClaimed(sessionID),
                      sdkJobs?.isWatching(sessionID) != true else { continue }
                endRun(job.id, shared: job.shared, startedAt: run.at, sessionID: sessionID, JobRunEnd(
                    at: now, detail: "Crow restarted before it recorded how this run ended."))
            }
        }
    }

    /// Local jobs plus the shared ones this process knows about.
    private func allJobs() -> [JobConfig] {
        jobsProvider() + (sharedJobs?.definitions ?? [])
    }

    public func start() {
        // Adopt any already-done job sessions we aren't watching so they still
        // auto-complete after a relaunch, or if they predate this feature — the
        // in-memory watch is otherwise lost and the run lingers in `.active`
        // (CROW-579). Runs post-hydration (`start()` is wired after
        // `hydrateState`), so restored sessions/terminals are present.
        reconcileUnwatchedJobs(now: Date())

        // First tick after one interval — gives the app a grace period at
        // launch and lets overdue jobs fire shortly after.
        timer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        timer?.tolerance = tickInterval / 4
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Tick

    /// Evaluate jobs once: reconcile/auto-complete watched runs, then fire any
    /// enabled job that is due. Invoked by the `Timer` in the desktop app, and
    /// driven directly by an explicit async loop in the headless daemon (which
    /// has no `RunLoop.main` to run the Timer) (CROW-581). Returns the runs it
    /// started, so tests can await them.
    @discardableResult
    public func tick() -> [Task<Void, Never>] {
        let now = Date()
        // Adopt any active job sessions we aren't already watching (relaunched
        // or predating the feature) so they can auto-complete too (CROW-579).
        reconcileUnwatchedJobs(now: now)
        // Auto-complete any job runs that have finished successfully. Runs on
        // every tick regardless of whether jobs are due (CROW-561).
        checkFinishedRuns(now: now)
        // Terminal runs with prompts left go on (crow#1987).
        resumeDeliveries()
        // SDK runs move on their turns' ends; the tick is the fallback for a
        // poke that never came (crow#1633).
        sdkJobs?.advanceAll()

        guard let devRoot = devRootProvider() else { return [] }
        // Runs the last crowd was stopped in the middle of go on: SDK Manager
        // runs from their next prompt (crow#1980), and shared ones still save
        // their state (#1709). Before any job fires, so none runs again, and
        // no new run's prune can take their directories.
        if !resumedInterruptedRuns {
            resumedInterruptedRuns = true
            let going = managerJobs.resumeRuns(devRoot: devRoot)
            managerJobs.resumeInterruptedSaves(devRoot: devRoot, skipping: going)
            endLostRuns(now: now)
        }
        var started: [Task<Void, Never>] = []
        for job in jobsProvider() where job.enabled {
            guard !inFlight.contains(job.id) else { continue }
            let baseline = job.lastRunAt ?? job.createdAt
            guard let next = job.nextRunDate(after: baseline), next <= now else { continue }
            if let task = fire(job, devRoot: devRoot, manual: false) { started.append(task) }
        }

        // Shared jobs fire per period, and only for the machine that claims it
        // (ADR 0036). Local jobs above are untouched by any of this. A shared
        // job may open a fresh Manager (#1709), but never targets an existing
        // one (a session id names a Manager on one machine; CROW-1606), so a
        // definition that does is never claimed.
        guard let sharedJobs else { return started }
        for job in sharedJobs.definitions where job.enabled && job.target.canBeShared {
            guard let period = Self.sharedClaimDue(
                job: job, now: now,
                inFlight: inFlight.contains(job.id),
                canRun: canRunProvider(job),
                settledPeriod: settledPeriods[job.id],
                retryAfter: claimRetryAfter[job.id]
            ) else { continue }
            if let task = fireShared(job, period: period, devRoot: devRoot, now: now) { started.append(task) }
        }
        return started
    }

    /// The period to try to claim for a shared job this tick, or `nil` to skip
    /// it. Pure so it's unit-testable.
    nonisolated static func sharedClaimDue(
        job: JobConfig,
        now: Date,
        inFlight: Bool,
        canRun: Bool,
        settledPeriod: String?,
        retryAfter: Date?
    ) -> SharedJobPeriod? {
        guard job.enabled, job.shared, !inFlight, canRun else { return nil }
        if let retryAfter, retryAfter > now { return nil }
        guard let period = SharedJobPeriod.current(for: job, at: now) else { return nil }
        return period.key == settledPeriod ? nil : period
    }

    /// Claim a shared job's period, and launch it only if this machine won.
    @discardableResult
    private func fireShared(_ job: JobConfig, period: SharedJobPeriod, devRoot: String, now: Date) -> Task<Void, Never>? {
        guard let sharedJobs, markInFlight(job.id) else { return nil }
        return Task { @MainActor in
            let result = await sharedJobs.claim(job: job, period: period, at: now)
            switch result {
            case .won:
                self.settledPeriods[job.id] = period.key
                self.claimRetryAfter[job.id] = nil
                CrowLog.info("[JobScheduler] shared job '\(job.name)' claimed \(period.key); launching")
                // `launchMarked` clears the in-flight mark when it finishes.
                _ = try? await self.launchMarked(job, devRoot: devRoot, manual: false)
            case .lost(let holder):
                self.settledPeriods[job.id] = period.key
                self.claimRetryAfter[job.id] = nil
                self.inFlight.remove(job.id)
                CrowLog.info("[JobScheduler] shared job '\(job.name)' \(period.key) is held by \(holder?.machine ?? "another machine")")
            case .unreachable(let reason):
                self.claimRetryAfter[job.id] = Date().addingTimeInterval(self.claimRetryDelay)
                self.inFlight.remove(job.id)
                CrowLog.info("[JobScheduler] shared job '\(job.name)' not claimed: \(reason)")
            }
        }
    }

    // MARK: - Manual run

    /// Why a manual run request could not launch (CROW-604).
    public enum RunNowError: Error, LocalizedError, Equatable {        case noDevRoot
        case jobNotFound
        case alreadyRunning
        case launchFailed
        /// A Manager job's Manager was busy, so nothing was sent (CROW-1606).
        case managerBusy(AgentReadinessState)
        /// A Manager job's Manager was idle but not free: another run's
        /// prompts were still going in, or (Claude Code) its composer held a
        /// draft or another screen was up, so nothing was sent. The string
        /// finishes "The Manager is …".
        case managerNotReady(String)
        /// A Manager job's Manager can't take a prompt: gone, exited, or the
        /// paste failed (CROW-1606).
        case managerUnavailable(String)
        /// The job was deleted, retargeted or disabled before its prompt went
        /// in (CROW-1606).
        case jobWithdrawn(String)
        /// A shared fresh-Manager job's state couldn't be restored, so no
        /// Manager was opened (#1709).
        case stateUnavailable(String)

        public var errorDescription: String? {            switch self {
            case .noDevRoot: "No dev root configured"
            case .jobNotFound: "Job not found"
            case .alreadyRunning: "Job is already running"
            case .launchFailed: "Failed to launch job (no non-empty prompts, or the repo/worktree or Manager could not be prepared)"
            case .managerBusy(let state):
                "The Manager is \(ManagerJobRunner.describe(state)), so nothing was sent. Run the job again once it is idle."
            case .managerNotReady(let what):
                "The Manager is \(what), so nothing was sent. Run the job again once it is free."
            case .managerUnavailable(let why): "\(why), so nothing was sent."
            case .jobWithdrawn(let why): "\(why) before its prompt went in, so nothing was sent."
            case .stateUnavailable(let why): "\(why), so no Manager was opened."
            }
        }
    }

    /// The reason a `runNow` request would be rejected, or `nil` if it can
    /// proceed. Pure so it's unit-testable (like `finishDecision`).
    public nonisolated static func runNowPrecheck(        jobID: UUID, jobs: [JobConfig], devRoot: String?, inFlight: Set<UUID>
    ) -> RunNowError? {
        guard devRoot != nil else { return .noDevRoot }
        guard jobs.contains(where: { $0.id == jobID }) else { return .jobNotFound }
        guard !inFlight.contains(jobID) else { return .alreadyRunning }
        return nil
    }

    /// Fire a job on demand, regardless of its enabled flag or schedule.
    /// Fire-and-forget (Settings UI "Run now"); the outcome lands in the
    /// job's run history. A Manager job doesn't wait for a busy Manager.
    /// A shared job run by hand claims no period: the operator asked for this
    /// run on this machine, and the scheduled one still happens (ADR 0036).
    public func runNow(_ jobID: UUID) {
        guard let devRoot = devRootProvider() else { return }
        guard let job = allJobs().first(where: { $0.id == jobID }) else { return }
        fire(job, devRoot: devRoot, manual: true)
    }

    /// Fire a job on demand and report the launched session/terminal, so the
    /// `job run` RPC can return them to the CLI (CROW-604). Same semantics as
    /// `runNow(_:)` — the enabled flag and schedule are ignored — but launch
    /// problems surface as `RunNowError` instead of being dropped. An SDK run
    /// (crow#1633) has no terminal, and returns once its first prompt went to
    /// the runner (or couldn't yet: delivery keeps trying).
    public func runNowReporting(_ jobID: UUID) async throws -> JobLaunch {
        if let error = Self.runNowPrecheck(
            jobID: jobID, jobs: allJobs(), devRoot: devRootProvider(), inFlight: inFlight
        ) {
            throw error
        }
        guard let devRoot = devRootProvider(),
              let job = allJobs().first(where: { $0.id == jobID }),
              markInFlight(job.id) else {
            // Providers changed between the precheck and here — treat as busy.
            throw RunNowError.alreadyRunning
        }
        return try await launchMarked(job, devRoot: devRoot, manual: true)
    }

    /// Launch one job: guard against double-launch, then hand off to
    /// `launchMarked`. Shared by `tick()` (scheduled) and `runNow(_:)` (manual).
    @discardableResult
    private func fire(_ job: JobConfig, devRoot: String, manual: Bool) -> Task<Void, Never>? {
        guard markInFlight(job.id) else { return nil }
        return Task { @MainActor in
            _ = try? await self.launchMarked(job, devRoot: devRoot, manual: manual)
        }
    }

    /// Mark a job as launching. Returns `false` if it already is — the caller
    /// must not proceed. Synchronous so check-and-insert is atomic on the
    /// MainActor, closing the double-launch window between two callers.
    private func markInFlight(_ id: UUID) -> Bool {
        guard !inFlight.contains(id) else { return false }
        inFlight.insert(id)
        return true
    }

    /// Run one job and report its record. A repo job spins up the
    /// worktree/session/agent terminal, persists the run time, then delivers
    /// any remaining prompts; a Manager job goes to `ManagerJobRunner`.
    /// Requires a successful `markInFlight`; clears the mark when done.
    private func launchMarked(
        _ job: JobConfig, devRoot: String, manual: Bool
    ) async throws -> JobLaunch {
        defer { inFlight.remove(job.id) }
        if job.target.isManager {
            return try await launchManagerJob(job, devRoot: devRoot, manual: manual)
        }
        // The job agent, read once: the runtime is chosen for it, and the run's
        // session is created with it (crow#1875).
        let agent = appState.agentKind(for: .job)
        let settings = sdkRuntimeProvider()
        let host = await sdkHostProvider(Self.wantedRuntime(job: job, settings: settings), agent)
        let choice = Self.runRuntime(
            job: job, settings: settings, agent: agent, sdkAvailable: sdkJobs != nil, host: host)
        if let warning = choice.warning {
            CrowLog.info("[JobScheduler] WARNING: job '\(job.name)': \(warning)")
        }
        // A shared job's run is its claim, already published (ADR 0036): its
        // record stays on this machine, and a failed launch isn't retried.
        guard let result = await launchJob(job, devRoot, choice.runtime, agent) else {
            // Not advancing the schedule keeps the old retry-next-tick
            // behavior; `recordRun` keeps one record for a failing streak.
            record(job.id, shared: job.shared, JobRunRecord(
                at: Date(), outcome: .failed,
                detail: "No non-empty prompts, or the repo or worktree could not be prepared (see the daemon log).",
                manual: manual), advancesSchedule: job.shared)
            throw RunNowError.launchFailed
        }
        // Persist run time first so the job isn't re-fired next tick.
        record(job.id, shared: job.shared, JobRunRecord(
            at: Date(), outcome: .launched, sessionID: result.sessionID, manual: manual,
            running: result.terminalID == nil), advancesSchedule: true)
        guard let terminalID = result.terminalID else {
            // An SDK run (crow#1633): its turns, not a terminal, drive it.
            await sdkJobs?.begin(sessionID: result.sessionID)
            return result
        }
        // Watch this run so its session auto-completes on success (CROW-561).
        watchedRuns[result.sessionID] = RunWatch(
            terminalID: terminalID,
            startedAt: Date(),
            promptsDeliveredAt: nil
        )
        deliverRemainingPrompts(job, sessionID: result.sessionID, terminalID: terminalID)
        return result
    }

    /// The runtime a run of `job` uses (crow#1633), and a warning to log when
    /// the job asked for the SDK and can't have it. Pure so it's
    /// unit-testable.
    ///
    /// The SDK only when all hold: the global flag is on, the job's own
    /// choice (else `sdkRuntime.byKind.job`) is `sdk`, the job agent is one
    /// the SDK runs jobs on (Claude Code, Codex since crow#1875, OpenCode since
    /// crow#2039), `host` (this host's runtime check) says it can start Codex
    /// or OpenCode when that is the agent, and this process drives SDK jobs.
    /// Otherwise a terminal, as before. A Manager job isn't decided here: it runs on its Manager's
    /// runtime (`ManagerJobRunner`).
    ///
    /// On the SDK the run's mode is the jobs mode (D12, ADR 0042): `auto`
    /// while `jobsAutoPermissionMode` is on, else `default`; on OpenCode only
    /// the operator's own choice for its jobs makes it `auto`. A terminal run
    /// keeps its own launch (Codex: `-a never -s workspace-write`). Neither
    /// turns approvals off with full access.
    public nonisolated static func runRuntime(
        job: JobConfig, settings: SDKRuntimeSettings, agent: AgentKind, sdkAvailable: Bool,
        host: AgentRuntimeStatus? = nil
    ) -> (runtime: AgentRuntime, warning: String?) {
        guard wantedRuntime(job: job, settings: settings) == .sdk else { return (.terminal, nil) }
        if let refusal = SDKRuntimeSettings.refusal(agent: agent, kind: .job) {
            let why = if case .unsupportedAgentKind = refusal {
                "the SDK runtime doesn't run scheduled jobs on \(agent.rawValue)"
            } else {
                "the SDK runtime runs \(SDKRuntimeSettings.supportedAgentsDescription) only and the "
                    + "job agent is \(agent.rawValue)"
            }
            return (.terminal, why + ", so this run uses a terminal")
        }
        if SDKRuntimeSettings.needsHostCheck(agent: agent), let harness = AgentRuntimeHarness(agent: agent),
           host?.ready(for: harness) != true {
            let why = host?.problems(for: harness).joined(separator: " ") ?? ""
            return (.terminal, "the SDK runtime can't start \(harness.rawValue) on this host ("
                + (why.isEmpty ? "Crow hasn't checked its host yet" : why) + "), so this run uses a terminal")
        }
        guard sdkAvailable else {
            return (.terminal, "this Crow process can't run jobs on the SDK runtime (no event store: restart Crow "
                + "after turning the SDK runtime on), so this run uses a terminal")
        }
        return (.sdk, nil)
    }

    /// The runtime a run of `job` asks for, before the agent and the host
    /// have their say: the job's own, else the jobs default, while the flag
    /// is on. A repo job's only: a Manager job runs on its Manager's runtime.
    nonisolated static func wantedRuntime(job: JobConfig, settings: SDKRuntimeSettings) -> AgentRuntime {
        guard !job.target.isManager, settings.enabled else { return .terminal }
        return job.agentRuntime ?? settings.runtime(for: .job)
    }

    /// A Manager job's run (CROW-1606). Every outcome of a local job is
    /// recorded; a scheduled run advances the schedule whatever happened, a
    /// manual one only when it sent. A shared job's run is its claim (ADR
    /// 0036), and its outcome stays on this machine (`sharedRuns`). An SDK run
    /// goes on after this returns; its record gets its end then (crow#1980).
    private func launchManagerJob(
        _ job: JobConfig, devRoot: String, manual: Bool
    ) async throws -> JobLaunch {
        do {
            let run = try await managerJobs.run(job, devRoot: devRoot, manual: manual, startedAt: Date())
            record(job.id, shared: job.shared, run.record, advancesSchedule: true)
            noteWorkspace(of: job, ranIn: run.sessionID, devRoot: devRoot)
            run.follow()
            return JobLaunch(
                sessionID: run.sessionID, terminalID: run.terminalID, runtime: run.terminalID == nil ? .sdk : .terminal)
        } catch let notRun as ManagerJobRunner.NotRun {
            record(job.id, shared: job.shared, notRun.record, advancesSchedule: job.shared || !manual)
            throw notRun.error
        }
    }

    /// Keep the workspace of the Manager a `.manager` job ran in on the job.
    /// A Manager opened in place of a gone one was reported with its own.
    private func noteWorkspace(of job: JobConfig, ranIn sessionID: UUID, devRoot: String) {
        guard job.target == .manager(sessionID: sessionID),
              let tag = managerJobs.manager(sessionID)?.managerWorkspaceTag,
              let name = ConfigStore.loadConfig(devRoot: devRoot)?.workspaces.first(where: { $0.id == tag })?.name,
              name != job.workspace else { return }
        onManagerWorkspace(job.id, name)
    }

    // MARK: - Multi-prompt delivery (best-effort)

    /// Deliver every prompt after the first non-empty one, once Claude has
    /// launched, spaced by `promptGap`.
    private func deliverRemainingPrompts(_ job: JobConfig, sessionID: UUID, terminalID: UUID) {
        let remaining = job.prompts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .dropFirst()
        setPromptsToSend(Array(remaining), sessionID: sessionID)
        waitForAgentLaunched(terminalID: terminalID, polls: 0) { [weak self] in
            if remaining.isEmpty {
                // Single-prompt job: the sole prompt launches with the agent, so
                // the run is fully delivered once the terminal reports launched.
                self?.markPromptsDelivered(sessionID: sessionID)
            } else {
                self?.deliverNextPrompt(sessionID: sessionID)
            }
        }
    }

    /// Poll the readiness machine until the terminal reports `.agentLaunched`,
    /// then run `then`. Bounded so a stuck launch doesn't poll forever.
    private func waitForAgentLaunched(terminalID: UUID, polls: Int, then: @escaping () -> Void) {
        if appState.terminalReadiness[terminalID] == .agentLaunched {
            then()
            return
        }
        guard polls < maxLaunchWaitPolls else {
            CrowLog.info("[JobScheduler] gave up waiting for agent launch on \(terminalID)")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.waitForAgentLaunched(terminalID: terminalID, polls: polls + 1, then: then)
        }
    }

    /// Go on with every terminal run that has prompts left: one whose snooze
    /// ended, one a previous crowd was sending, one whose agent wasn't there. A
    /// finished run's prompts are dropped, so reopening it sends nothing.
    private func resumeDeliveries() {
        for session in appState.sessions where session.kind == .job && session.jobPromptsToSend?.isEmpty == false {
            if SessionSnooze.isOpen(session) {
                // Its terminal was recreated: the next tick watches the new one.
                if let run = watchedRuns[session.id],
                   appState.terminals[session.id]?.contains(where: { $0.id == run.terminalID }) != true {
                    watchedRuns[session.id] = nil
                }
                deliverNextPrompt(sessionID: session.id)
            } else {
                CrowLog.info("[JobScheduler] job session \(session.id) is finished; its remaining prompts aren't sent")
                setPromptsToSend([], sessionID: session.id)
            }
        }
    }

    /// Send the run's next prompt after `promptGap`, so it doesn't collide with
    /// Claude still processing the previous one, then go on with the one after
    /// it. One at a time per run. What is in the way is looked at before the gap
    /// and after it, and leaves the prompt for a later tick.
    private func deliverNextPrompt(sessionID: UUID) {
        guard !delivering.contains(sessionID), nextPrompt(sessionID: sessionID) != nil else { return }
        delivering.insert(sessionID)
        DispatchQueue.main.asyncAfter(deadline: .now() + promptGap) { [weak self] in
            guard let self else { return }
            self.delivering.remove(sessionID)
            guard let next = self.nextPrompt(sessionID: sessionID) else { return }
            do {
                try self.sendPrompt(next.terminal, next.prompts[0] + "\n")
            } catch {
                CrowLog.info("[JobScheduler] job session \(sessionID): a prompt didn't go in (\(error)); trying again")
                return
            }
            self.setPromptsToSend(Array(next.prompts.dropFirst()), sessionID: sessionID)
            if next.prompts.count == 1 {
                // Every prompt has been sent: the run is now eligible to finish.
                self.markPromptsDelivered(sessionID: sessionID)
            } else {
                self.deliverNextPrompt(sessionID: sessionID)
            }
        }
    }

    /// The prompts `sessionID`'s terminal run has left and the terminal they go
    /// to, or nil while none may be sent: the session is finished, set aside
    /// with no end time (crow#1987), or on the SDK runtime now, the run is out
    /// of time, or its agent isn't there to take it.
    private func nextPrompt(sessionID: UUID) -> (prompts: [String], terminal: SessionTerminal)? {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              let prompts = session.jobPromptsToSend, !prompts.isEmpty,
              SessionSnooze.isOpen(session), !session.isHeld, session.agentRuntime == .terminal,
              // As an SDK run's limit: from its start, or from when the
              // operator let it go.
              Date().timeIntervalSince(max(session.createdAt, session.snoozeHoldEndedAt ?? .distantPast)) < maxWatchDuration,
              let terminal = appState.terminals[sessionID]?.first(where: \.isManaged),
              appState.terminalReadiness[terminal.id] == .agentLaunched,
              agentTakesPrompts(session, terminal: terminal)
        else { return nil }
        return (prompts, terminal)
    }

    /// Whether a prompt typed into `terminal` now reaches the agent as one.
    /// What waits is kept, so anything short of a clear yes waits. A shell, or
    /// a pane tmux can't name, would run the prompt as a command, also while a
    /// launch is still pending there, which reads `starting` and not `exited`.
    /// An approval would take it as its answer, and at a usage limit it is lost.
    private func agentTakesPrompts(_ session: Session, terminal: SessionTerminal) -> Bool {
        guard let panes = paneCommands(), let command = panes[terminal.id],
              !AgentReadiness.paneIsShell(command) else { return false }
        switch SessionNeeds.agentState(for: session, appState: appState, paneCommands: panes, now: Date()) {
        case .idle?, .working?: return true
        case .starting?, .waitingPermission?, .usageLimited?, .exited?, nil: return false
        }
    }

    /// Keep what a terminal run still has to send on its session, in the store
    /// too, so a restart doesn't lose it.
    private func setPromptsToSend(_ prompts: [String], sessionID: UUID) {
        guard let index = appState.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let left = prompts.isEmpty ? nil : prompts
        guard appState.sessions[index].jobPromptsToSend != left else { return }
        appState.sessions[index].jobPromptsToSend = left
        sessionService.store.mutate { data in
            guard let i = data.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
            data.sessions[i].jobPromptsToSend = left
        }
    }

    // MARK: - Auto-complete on finish (CROW-561)

    /// Record that a watched run has had all of its prompts delivered, starting
    /// the settle window before it can be judged finished.
    private func markPromptsDelivered(sessionID: UUID) {
        watchedRuns[sessionID]?.promptsDeliveredAt = Date()
    }

    // MARK: - Reconcile unwatched runs (CROW-579)

    /// Adopt any active `.job` session we aren't already watching so it can be
    /// auto-completed like a run we fired ourselves. Covers runs this process
    /// never watched: the app was relaunched after the run finished (the
    /// in-memory `watchedRuns` was lost), or the run predates CROW-566.
    ///
    /// A run with prompts left to send (`Session.jobPromptsToSend`) isn't
    /// finished until they are sent: its watch has no `promptsDeliveredAt` yet.
    ///
    /// Otherwise the adopted watch stamps both `startedAt` and
    /// `promptsDeliveredAt` at `now`, which does two things:
    /// - The run is inside the settle window, so `finishDecision` won't complete
    ///   it until a later tick when it is *still* at rest — i.e. at rest across a
    ///   full tick. That guards against completing a multi-prompt job mid-gap.
    /// - The `maxWatchDuration` cap counts from adoption, not the session's real
    ///   start, so a days-old predates-the-feature run is still eligible (using
    ///   its actual start would trip the cap and never complete it).
    ///
    /// Sessions already in `watchedRuns` (runs we fired) are skipped so their
    /// real delivery timestamp / settle timing is never disturbed.
    private func reconcileUnwatchedJobs(now: Date) {
        for session in appState.sessions where Self.shouldReconcile(
            kind: session.kind,
            status: session.status,
            held: session.isHeld,
            alreadyWatched: watchedRuns[session.id] != nil
        ) {
            // An SDK run (crow#1633) has no terminal to judge: it resumes from
            // its stored prompts and the store's turns and receipts.
            if session.agentRuntime == .sdk {
                sdkJobs?.adopt(session.id)
                continue
            }
            // Need the managed terminal to read readiness/activity; if it's gone
            // (e.g. the session was torn down mid-run) there's nothing to judge —
            // leave it `.active` so the anomaly surfaces rather than completing it.
            guard let terminalID = appState.terminals[session.id]?
                .first(where: { $0.isManaged })?.id else { continue }
            watchedRuns[session.id] = RunWatch(
                terminalID: terminalID,
                startedAt: now,
                promptsDeliveredAt: (session.jobPromptsToSend ?? []).isEmpty ? now : nil
            )
        }
    }

    /// Whether an unwatched session should be adopted for finish-watching on
    /// reconciliation (CROW-579). Pure so it's unit-testable without an
    /// `AppState`. The stateful caller additionally requires a managed terminal
    /// to derive readiness. A job the operator set aside with no end time
    /// (`Session.isHeld`) is adopted once that ends.
    static func shouldReconcile(
        kind: SessionKind,
        status: SessionStatus,
        held: Bool,
        alreadyWatched: Bool
    ) -> Bool {
        kind == .job && status == .active && !held && !alreadyWatched
    }

    /// Auto-complete watched job runs whose agent has finished successfully.
    ///
    /// A run completes when, after all its prompts were delivered plus a settle
    /// window, the agent has emitted a real finish event (`.done`) rather than
    /// still working, awaiting input / errored (`.waiting`), or never having
    /// started (`.idle`). Keyed purely on `AgentActivityState`, so it works the
    /// same across Claude/Codex/Cursor/OpenCode. See `finishDecision`.
    private func checkFinishedRuns(now: Date) {
        // Mutating `watchedRuns` inside the loop is safe: `for (_, _) in dict`
        // iterates a value copy, so the mutation just triggers copy-on-write.
        for (sessionID, run) in watchedRuns {
            let session = appState.sessions.first { $0.id == sessionID }
            // Set aside with no end time: not completed, and its time limit
            // counts from when that ends.
            if session?.isHeld == true { continue }
            let decision = Self.finishDecision(
                now: now,
                status: session?.status,
                startedAt: max(run.startedAt, session?.snoozeHoldEndedAt ?? .distantPast),
                promptsDeliveredAt: run.promptsDeliveredAt,
                readiness: appState.terminalReadiness[run.terminalID],
                activityState: appState.hookState(for: sessionID).activityState,
                finishSettleDelay: finishSettleDelay,
                maxWatchDuration: maxWatchDuration
            )
            switch decision {
            case .keepWaiting:
                continue
            case .stopWatching:
                watchedRuns[sessionID] = nil
            case .complete:
                sessionService.completeSession(id: sessionID)
                watchedRuns[sessionID] = nil
            }
        }
    }

    /// What to do with a watched run this tick — pure so it's unit-testable
    /// without an `AppState`/`SessionService`.
    enum RunDecision: Equatable {
        case keepWaiting    // still delivering, inside settle window, or agent busy
        case stopWatching   // session gone / no longer active / timed out
        case complete       // finished successfully → mark the session completed
    }

    /// Decide a watched run's fate from plain inputs. `status == nil` means the
    /// session no longer exists.
    ///
    /// Only `.done` counts as finished. `.idle` deliberately does **not**: across
    /// every agent kind it is set *only* on a fresh `SessionStart` (the default /
    /// never-started state), never as a resting state after work. Treating it as
    /// finished would silently complete failed launches (readiness parks at
    /// `.agentLaunched` with no agent, so no hook event ever arrives and the state
    /// stays the default `.idle`), still-booting agents, and TUI agents reasoning
    /// before their first tool call — the exact "silently completed" outcome this
    /// feature must avoid. `.done`, by contrast, is only produced by a real finish
    /// event (Claude/Codex `Stop`, or a TUI `Stop`/`Notification` safety-net),
    /// which proves the agent actually ran.
    ///
    /// Known limitation: OpenCode/Cursor map an error `Notification`
    /// (e.g. `session.error`) to `.done` when no top-level Stop was recorded, so an
    /// errored TUI run can complete as "success". Claude/Codex errored runs
    /// (`StopFailure` → `.waiting`) are correctly left active.
    static func finishDecision(
        now: Date,
        status: SessionStatus?,
        startedAt: Date,
        promptsDeliveredAt: Date?,
        readiness: TerminalReadiness?,
        activityState: AgentActivityState,
        finishSettleDelay: TimeInterval,
        maxWatchDuration: TimeInterval
    ) -> RunDecision {
        // Session deleted, or manually moved out of active → stop watching.
        guard let status, status == .active else { return .stopWatching }
        // Safety cap so a blocked/erroring run doesn't linger forever.
        if now.timeIntervalSince(startedAt) >= maxWatchDuration { return .stopWatching }
        // Not all prompts delivered yet, or still inside the settle window.
        guard let deliveredAt = promptsDeliveredAt,
              now.timeIntervalSince(deliveredAt) >= finishSettleDelay else { return .keepWaiting }
        // The agent must have actually launched.
        guard readiness == .agentLaunched else { return .keepWaiting }

        switch activityState {
        case .idle, .working, .waiting:
            // Not finished: `.idle` is the never-started default, `.working` is
            // in-progress, `.waiting` is awaiting input or errored. All stay
            // active so the run surfaces rather than being silently completed.
            return .keepWaiting
        case .done:
            return .complete
        }
    }
}

/// What one job run launched (crow#1633): its session, its agent terminal (nil
/// for an SDK run, which has none), and the runtime it runs on.
public struct JobLaunch: Sendable, Equatable {
    public var sessionID: UUID
    public var terminalID: UUID?
    public var runtime: AgentRuntime

    public init(sessionID: UUID, terminalID: UUID?, runtime: AgentRuntime) {
        self.sessionID = sessionID
        self.terminalID = terminalID
        self.runtime = runtime
    }
}
