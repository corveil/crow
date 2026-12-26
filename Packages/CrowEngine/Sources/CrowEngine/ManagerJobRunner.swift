import CrowCore
import CrowPersistence
import CrowTerminal
import Foundation

/// The tmux side of a Manager job run (CROW-1606), injectable for tests,
/// which have no tmux server.
public struct ManagerJobIO {
    /// One read of every pane's foreground command, for the agent state.
    public var paneCommands: @MainActor () -> [UUID: String]?
    /// Type text into a pane: one bracketed paste, and a trailing newline
    /// submits it. Throws when the text did not reach the pane.
    public var send: @MainActor (SessionTerminal, String) throws -> Void
    /// Wait between polls of a busy Manager.
    public var sleep: @MainActor (TimeInterval) async -> Void
    /// What a Claude Code agent's composer holds, read from the pane the way
    /// auto-compact reads it before its `/compact` paste (``ClaudeComposer``).
    public var composer: @MainActor (SessionTerminal) -> ClaudeComposer.State

    public init(
        paneCommands: @escaping @MainActor () -> [UUID: String]?,
        send: @escaping @MainActor (SessionTerminal, String) throws -> Void,
        sleep: @escaping @MainActor (TimeInterval) async -> Void,
        composer: @escaping @MainActor (SessionTerminal) -> ClaudeComposer.State
    ) {
        self.paneCommands = paneCommands
        self.send = send
        self.sleep = sleep
        self.composer = composer
    }

    @MainActor public static var live: ManagerJobIO {
        ManagerJobIO(
            paneCommands: { TerminalRouter.paneCurrentCommands() },
            send: { try TerminalRouter.deliver($0, text: $1) },
            sleep: { seconds in
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            },
            composer: { terminal in
                TmuxBackend.shared.captureVisibleText(id: terminal.id, escapes: true)
                    .map(ClaudeComposer.state(ofCapture:)) ?? .notFound
            })
    }
}

/// Runs jobs whose target is a Manager (CROW-1606): no repo, worktree, branch
/// or job session.
///
/// - `.manager(sessionID)`: looks the Manager up on each run, and sends the
///   first prompt once it is ready (below): typed into its agent terminal, the
///   way `crow send` addresses it, or as one turn when it runs on the SDK
///   (crow#1980, `ManagerJobRunner+SDK.swift`). A scheduled run waits for a busy Manager
///   (polling every `busyPoll`, up to `busyWaitLimit(for:)`) and then skips;
///   a manual run (`crow job run`, Run now) never waits. Either way the run
///   record says which. When that Manager no longer exists, the run opens
///   another in the job's workspace (else `defaults.managerWorkspace`), as
///   `.newManager` does, and points the job at it, so later runs go there. With
///   no workspace to open it in, the run fails.
/// - `.newManager`: opens a fresh Manager tagged with the job's workspace,
///   `create-manager` style, with the first prompt as its launch argv (a
///   slash command wrapped so it still runs behind the workspace brief).
///   A shared job's run (#1709) first restores the job's state from the
///   shared jobs repo into a directory in the Manager's own folder, which its
///   terminals see as `$CROW_JOB_STATE_DIR`. Once the run's last turn has
///   ended, the directory is saved back, compare-and-swap against the version
///   it restored, and removed: the run is over (see `restoreState` /
///   `finishState`). crowd keeps a record of the restore in its own folder,
///   so a run cut off by a restart is saved on the next start
///   (`resumeInterruptedSaves`). The Manager runs on the runtime new Managers
///   use, unless the job pins a terminal. On the SDK its first prompt is its
///   brief, and the run ends when its last turn does.
///
/// Later prompts go in one at a time, each once the Manager is ready again.
/// One that never goes in adds a record to the job's history saying why.
///
/// A run re-reads its job before every paste. Once the job is deleted or
/// retargeted, or a scheduled run's job is disabled, the run sends nothing
/// more: a run still waiting for a busy Manager types nothing into it.
///
/// Ready, for a Manager in a terminal, means:
/// - `agent_state` is idle (``AgentStateReport``, the detector
///   `crow send --wait-ready` and auto-compact use);
/// - no other run holds the Manager. A run claims it from its first prompt
///   until `promptGap` after its last, because the hook that flips it to
///   working can lag the paste, and one run's later prompts shouldn't be
///   interleaved with another's;
/// - for Claude Code, its composer is empty (``ClaudeComposer``, the check
///   auto-compact makes before pasting), so a paste never joins an
///   operator's unsent draft. A Manager that the run saw busy gets one more
///   poll once it reads ready, so an operator replying to the turn that just
///   ended has started typing by the time the composer is read.
///
/// An SDK Manager is ready when `agent_state` is idle and no other run holds
/// it. One whose runner stopped or was parked (crow#1818) is ready too: the
/// send starts it. A run holds an SDK Manager until its last turn ends.
@MainActor
final class ManagerJobRunner {
    private let appState: AppState
    let io: ManagerJobIO
    /// Opens a Manager: `(name, cwd, first prompt, workspace id, session id,
    /// runtime) -> session id`. A nil runtime is the one new Managers use. The run picks the session id, so a shared job's state
    /// directory, named for it, exists before the Manager's terminal opens.
    /// A seam for tests; production calls `SessionService.createManagerSession`.
    var createManager: (String, String, String, UUID, UUID, AgentRuntime?) async -> UUID
    /// The SDK job runner, whose event store says what became of a turn. Nil:
    /// this process can't follow SDK runs, so fresh Managers get a terminal.
    var sdk: () -> SDKJobRunner? = { nil }
    /// Send one queued turn to an SDK Manager, starting its runner when it is
    /// stopped or parked: `(session, text, message id)`.
    var sendToSDK: (UUID, String, UUID) async throws -> Void = { _, _, _ in
        throw AgentInputError.noRoute("This Crow process doesn't run the SDK runtime")
    }
    /// Wait (bounded) for a fresh SDK Manager's launch.
    var awaitLaunch: (UUID) async -> ManagerSDKLaunchOutcome? = { _ in nil }
    /// A fresh Manager's whole first message: `(workspace id, first prompt)`.
    var brief: (UUID, String) -> String = { $1 }
    /// An SDK run is over: its record gets its end.
    var onRunEnded: (ManagerSDKRun, JobRunEnd) -> Void = { _, _ in }
    /// An SDK run goes on after a restart: recorded now if it wasn't yet.
    var onRunResumed: (ManagerSDKRun) -> Void = { _ in }
    /// A run opened a Manager in place of one that is gone: `(gone, new,
    /// workspace name)`. Every job aimed at the first now runs in the second.
    var onManagerReplaced: (UUID, UUID, String) -> Void = { _, _, _ in }
    /// Managers opened in place of ones that are gone, and the runs waiting
    /// for one being opened.
    var replacements: [UUID: (id: UUID, workspace: String)] = [:]
    var replacing: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    /// Where a shared fresh-Manager run's state comes from and goes back to
    /// (#1709). The scheduler wires it to its `sharedJobs`. Nil: no shared
    /// jobs here, and such a run fails rather than start without its state.
    var sharedJobs: () -> SharedJobsService? = { nil }
    /// Where crowd keeps its records of shared runs' restores (#1709): its own
    /// data folder, which the Manager's agent can't write.
    let recordsDirectory: URL
    /// Where crowd keeps its records of SDK runs under way (crow#1980).
    var runsDirectory: URL {
        recordsDirectory.deletingLastPathComponent().appendingPathComponent("manager-job-runs", isDirectory: true)
    }
    /// Sessions whose run still needs its state directory: from the restore
    /// until the save, so a prune can't take it.
    var pendingState: Set<UUID> = []
    /// Whether a fresh Manager's brief file (its first prompt, passed as
    /// launch argv) was written: the check `create-manager` reports as
    /// `seeded`. A seam for tests.
    var briefWritten: (UUID) -> Bool = { id in
        FileManager.default.fileExists(atPath: TodoRPC.explorePromptPath(sessionID: id))
    }
    /// A later prompt of a sent run never went in: `(job id, record)`. The
    /// scheduler records it without advancing the schedule.
    var onFollowUpNotSent: (UUID, JobRunRecord) -> Void = { _, _ in }
    /// The job as it is now (nil once deleted), re-read before every paste.
    /// The scheduler wires it to its `jobsProvider`; unwired, every job reads
    /// as deleted, so a run fails closed and types nothing.
    var currentJob: (UUID) -> JobConfig? = { _ in nil }
    /// Whether deterministic dispatch locks the primary Manager (crow#1805),
    /// read before every paste. The scheduler wires it to the config; unwired,
    /// the primary is open.
    var primaryLocked: () -> Bool = { false }

    /// The run that holds each Manager (see the type's doc).
    private struct Claim {
        let token: UUID
        let jobID: UUID
        let jobName: String
    }
    private var claims: [UUID: Claim] = [:]

    /// How often a busy Manager is polled.
    let busyPoll: TimeInterval
    /// The pause after a prompt is sent before checking for idle again, so the
    /// agent has picked the prompt up and no longer reads as idle.
    let promptGap: TimeInterval
    /// How long a later prompt waits for the Manager to finish the one before.
    nonisolated static let followUpWaitLimit: TimeInterval = 6 * 3600
    /// The longest a scheduled run waits for a busy Manager.
    nonisolated static let maxBusyWait: TimeInterval = 30 * 60

    init(
        appState: AppState,
        io: ManagerJobIO,
        createManager: @escaping (String, String, String, UUID, UUID, AgentRuntime?) async -> UUID,
        recordsDirectory: URL,
        busyPoll: TimeInterval = 15,
        promptGap: TimeInterval = 20
    ) {
        self.appState = appState
        self.io = io
        self.createManager = createManager
        self.recordsDirectory = recordsDirectory
        self.busyPoll = busyPoll
        self.promptGap = promptGap
    }

    /// Why a Manager run didn't send.
    struct NotRun: Error, Equatable {
        let record: JobRunRecord
        let error: JobScheduler.RunNowError
    }

    /// A run that started.
    struct Started {
        let record: JobRunRecord
        let sessionID: UUID
        /// Nil for a Manager on the SDK runtime, which has none.
        let terminalID: UUID?
        /// Sends the rest of the run. The caller records the run first, so its
        /// end always finds its record.
        let follow: @MainActor () -> Void
    }

    /// The Manager `id`, or nil when there is none.
    func manager(_ id: UUID) -> Session? {
        appState.sessions.first { $0.id == id && $0.isManager }
    }

    /// Run `job` once. Returns the run's record and the Manager session /
    /// agent terminal it used; throws `NotRun` (carrying the record) when
    /// nothing was sent. `startedAt` is the record's `at`.
    func run(_ job: JobConfig, devRoot: String, manual: Bool, startedAt: Date) async throws -> Started {
        let prompts = Self.nonEmptyPrompts(job)
        guard !prompts.isEmpty else {
            throw notRun(.failed, "The job has no non-empty prompts.", .launchFailed, startedAt, manual)
        }
        switch job.target {
        case .repo:
            preconditionFailure("ManagerJobRunner runs Manager jobs only")
        case .manager(let sessionID):
            // The primary is crowd's to make, never a job's.
            guard manager(sessionID) == nil, !PrimaryManagerLock.isPrimary(sessionID) else {
                return try await runInto(sessionID, prompts, job: job, manual: manual, startedAt: startedAt)
            }
            if let new = await replacement(for: sessionID) {
                // The job may name the old one again (its config was put back).
                // Unmoved, every run would be stopped as retargeted.
                replace(sessionID, with: new.id, workspace: new.workspace)
                var moved = job
                moved.target = .manager(sessionID: new.id)
                return try await runInto(new.id, prompts, job: moved, manual: manual, startedAt: startedAt)
            }
            defer { finishReplacing(sessionID) }
            return try await runFresh(
                prompts, job: job, devRoot: devRoot, manual: manual, startedAt: startedAt, replacing: sessionID)
        case .newManager:
            return try await runFresh(prompts, job: job, devRoot: devRoot, manual: manual, startedAt: startedAt)
        }
    }

    /// A run into a Manager that is already there.
    private func runInto(
        _ sessionID: UUID, _ prompts: [String], job: JobConfig, manual: Bool, startedAt: Date
    ) async throws -> Started {
        let first = try await sendFirst(prompts, to: sessionID, job: job, manual: manual, startedAt: startedAt)
        if let run = first.run {
            return Started(record: run.record, sessionID: sessionID, terminalID: nil) {
                self.follow(run, job: job, claim: first.claim)
            }
        }
        let record = JobRunRecord(
            at: startedAt, outcome: .sent, sessionID: sessionID,
            waitedSeconds: first.waited > 0 ? Int(first.waited.rounded()) : nil, manual: manual)
        return Started(record: record, sessionID: sessionID, terminalID: first.terminalID) {
            self.deliverFollowUps(
                prompts, to: sessionID, job: job, manual: manual, claim: first.claim, startedAt: startedAt)
        }
    }

    /// A run that opens a Manager: a `.newManager` job's, or one in place of
    /// `gone`, which the job is then pointed at.
    private func runFresh(
        _ prompts: [String], job: JobConfig, devRoot: String, manual: Bool, startedAt: Date, replacing gone: UUID? = nil
    ) async throws -> Started {
        // The first prompt is the Manager's launch argv, or its first message
        // on the SDK, after the workspace brief: same cap as `create-manager
        // --prompt`.
        let seed = Self.freshManagerPrompt(prompts[0], jobName: job.name)
        do {
            _ = try ManagerCreation.validatedPrompt(seed)
        } catch let error as ManagerCreation.InvalidRequest {
            throw notRun(.failed, error.description, .launchFailed, startedAt, manual)
        }
        let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
        let tag: ManagerWorkspaceTag.Decision
        do {
            tag = gone == nil
                ? try ManagerWorkspaceTag.resolve(requested: job.workspace, config: config)
                : try ManagerWorkspaceTag.resolve(requested: nil, context: job.workspace, config: config)
        } catch {
            if let gone {
                let why = "The Manager session \(gone.uuidString) no longer exists, and Crow can't tell which "
                    + "workspace to open another in"
                throw notRun(
                    .failed, why + ". Point the job at a Manager or a workspace (`crow job edit --id \(job.id.uuidString) "
                        + "--manager <session id|workspace>`), or set a default with `crow defaults set --manager-workspace NAME`.",
                    .managerUnavailable(why), startedAt, manual, sessionID: gone)
            }
            throw notRun(.failed, "Couldn't open a Manager in workspace '\(job.workspace)': \(Self.describe(error))",
                         .launchFailed, startedAt, manual)
        }
        // A shared job's run starts from the state its last run saved,
        // on whichever machine that was (#1709). Restored into a
        // directory named for the Manager about to open, so its agent
        // gets `$CROW_JOB_STATE_DIR`.
        let sessionID = UUID()
        var state: RestoredState?
        var savesState = false
        pendingState.insert(sessionID)
        defer { if !savesState { pendingState.remove(sessionID) } }
        if job.shared {
            do {
                state = try await restoreState(job, sessionID: sessionID, devRoot: devRoot)
            } catch {
                let why = "The job's state couldn't be restored from the shared jobs repo: \(Self.describe(error))"
                CrowLog.info("[JobScheduler] Job '\(job.name)': \(why)")
                throw notRun(.failed, why + "; no Manager was opened.", .stateUnavailable(why), startedAt, manual)
            }
        }
        if job.shared || gone != nil, let why = withdrawal(of: job, manual: manual) {
            if state != nil { discardState(sessionID: sessionID, devRoot: devRoot) }
            throw notRun(.skipped, "\(why) before its Manager opened; nothing was sent.",
                         .jobWithdrawn(why), startedAt, manual)
        }
        let names = Set(appState.managerSessions.map(\.name))
        // A replacement outlives this run, so it is named for the job alone.
        let name = gone == nil
            ? Self.managerName(jobName: job.name, at: startedAt, existing: names)
            : Self.uniqueName(Self.baseName(job.name), existing: names)
        let run = ManagerSDKRun(
            jobID: job.id, jobName: job.name, sessionID: sessionID, prompts: prompts, startedAt: startedAt,
            manual: manual, shared: job.shared,
            detail: gone == nil ? nil : "The job's Manager no longer exists, so Crow opened '\(name)' and pointed the job at it.",
            seededIn: tag.workspaceID, replacing: gone, workspace: tag.workspaceName)
        // Written before the Manager exists, so no restart loses its prompt.
        if sdk() != nil { remember(run) }
        let runtime: AgentRuntime? = sdk() == nil || job.agentRuntime == .terminal ? .terminal : nil
        let id = await createManager(name, devRoot, seed, tag.workspaceID, sessionID, runtime)
        // `create-manager`'s `seeded` check: the runner took the brief, or
        // the brief file was written and the pane came up. Without it the
        // Manager launched with no prompt, so the run failed, whatever the
        // agent does next. Its state, if any, is dropped unsaved: the run
        // never started.
        var unseeded: String?
        var terminal: SessionTerminal?
        if manager(id)?.agentRuntime == .sdk { unseeded = await awaitSeed(id) }
        let onSDK = manager(id)?.agentRuntime == .sdk
        if !onSDK {
            forget(run)
            terminal = manager(id).flatMap { AgentStateReport.agentTerminal(for: $0, appState: appState) }
            if !ManagerCreation.seeded(promptGiven: true, briefWritten: briefWritten(id), paneUp: terminal != nil) {
                unseeded = "\(TodoRPC.explorePromptPath(sessionID: id)) was not written, or its agent pane never came up"
            }
        }
        if let unseeded {
            forget(run)
            let why = "The new Manager '\(name)' launched without its first prompt (\(unseeded))"
            CrowLog.info("[JobScheduler] Job '\(job.name)': \(why)")
            if state != nil { discardState(sessionID: sessionID, devRoot: devRoot) }
            throw notRun(.failed, why + "; nothing was sent. Close it, or `crow send` it the prompt.",
                         .managerUnavailable(why), startedAt, manual, sessionID: id)
        }
        // The job as it now is, so the rest of the run isn't stopped as
        // retargeted.
        var job = job
        if let gone {
            job.target = .manager(sessionID: id)
            replace(gone, with: id, workspace: tag.workspaceName)
        }
        let token = claim(id, for: job)
        savesState = state != nil
        CrowLog.info("[JobScheduler] Job '\(job.name)': opened Manager '\(name)' (\(id.uuidString))")
        if onSDK {
            return Started(record: run.record, sessionID: id, terminalID: nil) {
                self.follow(run, job: job, claim: token, state: state)
            }
        }
        let record = JobRunRecord(at: startedAt, outcome: .sent, sessionID: id, detail: run.detail, manual: manual)
        return Started(record: record, sessionID: id, terminalID: terminal?.id) {
            self.deliverFollowUps(
                prompts, to: id, job: job, manual: manual, claim: token, startedAt: startedAt, state: state)
        }
    }

    // MARK: - Readiness

    /// The way into a Manager.
    enum Route {
        /// Type into this terminal.
        case terminal(SessionTerminal)
        /// Send a turn to its SDK runtime.
        case sdk
    }

    /// Whether a Manager can take a prompt now.
    private enum Readiness {
        case ready(Route)
        /// Not yet: what it is doing, as "The Manager is …" finishes it, and
        /// the error a manual run gets.
        case busy(String, JobScheduler.RunNowError)
        /// It won't take a prompt on its own.
        case unavailable(String)
    }

    /// `session`'s readiness for a run of `job` that holds `token` (nil
    /// before the run's first prompt).
    private func readiness(_ session: Session, job: JobConfig, holding token: UUID?) -> Readiness {
        let onSDK = session.agentRuntime == .sdk
        if onSDK, sdk() == nil {
            return .unavailable("The Manager runs on the SDK runtime, which this Crow process doesn't run")
        }
        var state = agentState(of: session)
        // No runner: the send starts one.
        if onSDK, state == .exited { state = .idle }
        switch Self.dispatch(for: state) {
        case .unavailable(let why):
            return .unavailable(why)
        case .wait(let state):
            return .busy(Self.describe(state), .managerBusy(state))
        case .send:
            if let holder = claims[session.id], holder.token != token {
                let what = holder.jobID == job.id
                    ? "taking the prompts of this job's previous run"
                    : "taking the prompts of job '\(holder.jobName)'"
                return .busy(what, .managerNotReady(what))
            }
            if onSDK { return .ready(.sdk) }
            guard let terminal = AgentStateReport.agentTerminal(for: session, appState: appState) else {
                return .unavailable("The Manager has no agent terminal")
            }
            // Only Claude Code's composer can be read.
            let composer = session.agentKind == .claudeCode ? io.composer(terminal) : nil
            if let what = Self.composerHold(composer) {
                return .busy(what, .managerNotReady(what))
            }
            return .ready(.terminal(terminal))
        }
    }

    // MARK: - Existing Manager

    /// Wait (scheduled runs only) for the Manager to be ready, then send it the
    /// first of `prompts` and claim the Manager. Returns its agent terminal, or
    /// the SDK run to follow; how long the run waited; and the claim.
    private func sendFirst(
        _ prompts: [String], to sessionID: UUID, job: JobConfig, manual: Bool, startedAt: Date
    ) async throws -> (terminalID: UUID?, run: ManagerSDKRun?, waited: TimeInterval, claim: UUID) {
        let waitLimit = manual ? 0 : Self.busyWaitLimit(for: job.schedule)
        var waited: TimeInterval = 0
        // Whether the Manager has had its settle poll since it last read busy.
        var settled = false
        while true {
            // crow#1805: a run aimed at the locked primary types nothing.
            if let why = lockRefusal(sessionID) {
                CrowLog.info("[JobScheduler] Job '\(job.name)': the primary Manager is locked; nothing was sent")
                throw notRun(.skipped, why, .primaryManagerLocked, startedAt, manual,
                             sessionID: sessionID, waited: waited)
            }
            // Re-read the session every poll: it can be deleted, or its
            // agent relaunched on a new pane, while the run waits.
            if let why = withdrawal(of: job, manual: manual) {
                CrowLog.info("[JobScheduler] Job '\(job.name)': \(why); nothing was sent")
                throw notRun(.skipped, "\(why) before its prompt went in; nothing was sent.",
                             .jobWithdrawn(why), startedAt, manual, sessionID: sessionID, waited: waited)
            }
            guard let session = manager(sessionID) else {
                throw notRun(.failed, "The Manager session \(sessionID.uuidString) no longer exists.",
                             .managerUnavailable("The Manager session no longer exists"),
                             startedAt, manual, sessionID: sessionID, waited: waited)
            }
            let busy: String
            let busyError: JobScheduler.RunNowError
            switch readiness(session, job: job, holding: nil) {
            case .ready(.sdk):
                let run = ManagerSDKRun(
                    jobID: job.id, jobName: job.name, sessionID: sessionID, prompts: prompts, startedAt: startedAt,
                    manual: manual, shared: job.shared, waitedSeconds: waited > 0 ? Int(waited.rounded()) : nil)
                // Claimed and written down before the send, which may take a
                // while (it can start the runner): no other run slips in, and
                // a restart in the middle doesn't send the prompt twice.
                let token = claim(sessionID, for: job)
                remember(run)
                do {
                    try await deliver(run, index: 0)
                    CrowLog.info("[JobScheduler] Job '\(job.name)': sent to Manager '\(session.name)' as a turn"
                        + (waited > 0 ? " after waiting \(Int(waited))s" : ""))
                    return (nil, run, waited, token)
                } catch {
                    release(sessionID, token: token)
                    forget(run)
                    guard Self.isTransient(error) else {
                        let why = Self.sentence(error)
                        throw notRun(.failed, "The Manager didn't take the prompt: \(why).",
                                     .managerUnavailable("The Manager didn't take the prompt (\(why))"),
                                     startedAt, manual, sessionID: sessionID, waited: waited)
                    }
                    busy = "not taking messages (\(Self.sentence(error)))"
                    busyError = .managerNotReady(busy)
                }
            case .ready(.terminal(let terminal)):
                if waited > 0, !settled {
                    // It just came back from a turn the run waited out.
                    settled = true
                    await io.sleep(busyPoll)
                    waited += busyPoll
                    continue
                }
                do {
                    try io.send(terminal, prompts[0] + "\n")
                } catch {
                    throw notRun(.failed, "The prompt did not reach the Manager's terminal: \(error)",
                                 .managerUnavailable("The prompt did not reach the Manager's terminal"),
                                 startedAt, manual, sessionID: sessionID, waited: waited)
                }
                // Claimed in the same main-actor turn as the readiness check
                // and the paste, so no other run can slip in between.
                let token = claim(sessionID, for: job)
                CrowLog.info("[JobScheduler] Job '\(job.name)': sent to Manager '\(session.name)'"
                    + (waited > 0 ? " after waiting \(Int(waited))s" : ""))
                return (terminal.id, nil, waited, token)
            case .unavailable(let why):
                throw notRun(.failed, why + ".", .managerUnavailable(why),
                             startedAt, manual, sessionID: sessionID, waited: waited)
            case .busy(let what, let error):
                settled = false
                busy = what
                busyError = error
            }
            guard waited < waitLimit else {
                let detail = waitLimit > 0
                    ? "The Manager was still \(busy) after \(Self.minutes(waited)); nothing was sent."
                    : "The Manager was \(busy); nothing was sent."
                CrowLog.info("[JobScheduler] Job '\(job.name)': skipped — \(detail)")
                throw notRun(.skipped, detail, busyError,
                             startedAt, manual, sessionID: sessionID, waited: waited)
            }
            await io.sleep(busyPoll)
            waited += busyPoll
        }
    }

    // MARK: - Claims

    /// Claim `sessionID` for `job`'s run. Returns the token that releases it.
    func claim(_ sessionID: UUID, for job: JobConfig) -> UUID {
        let token = UUID()
        claims[sessionID] = Claim(token: token, jobID: job.id, jobName: job.name)
        return token
    }

    /// Release `sessionID` if `token` still holds it.
    func release(_ sessionID: UUID, token: UUID) {
        if claims[sessionID]?.token == token { claims[sessionID] = nil }
    }

    /// Whether a run holds `sessionID` (for tests).
    func isClaimed(_ sessionID: UUID) -> Bool { claims[sessionID] != nil }

    /// Whether a run is still restoring into or saving from `sessionID`'s
    /// state directory (for tests).
    func holdsState(_ sessionID: UUID) -> Bool { pendingState.contains(sessionID) }

    // MARK: - Follow-up prompts

    /// Send every prompt after the first, one at a time, each once the
    /// Manager is ready again; then release the run's claim `promptGap` after
    /// the last. A prompt that never goes in ends delivery and is reported
    /// through `onFollowUpNotSent`: `skipped` when the job was withdrawn,
    /// `failed` when the Manager went away, wasn't ready within
    /// `followUpWaitLimit`, or the paste failed. A run with `state` then
    /// saves it once the Manager's last turn ends, however delivery went.
    private func deliverFollowUps(
        _ prompts: [String], to sessionID: UUID, job: JobConfig, manual: Bool, claim: UUID, startedAt: Date,
        state: RestoredState? = nil
    ) {
        Task { @MainActor in
            if await self.sendFollowUps(
                prompts, to: sessionID, job: job, manual: manual, claim: claim, startedAt: startedAt) {
                // Hold the Manager until the agent has picked the last prompt
                // up and no longer reads as idle.
                await self.io.sleep(self.promptGap)
            }
            self.release(sessionID, token: claim)
            if let state { await self.saveState(state, jobID: job.id, jobName: job.name) }
        }
    }

    /// Save a finished run's state, and let a prune have its directory.
    func saveState(_ state: RestoredState, jobID: UUID, jobName: String) async {
        await finishState(state, jobID: jobID, jobName: jobName)
        pendingState.remove(state.sessionID)
    }

    /// The body of `deliverFollowUps`. Returns whether every prompt went in.
    private func sendFollowUps(
        _ prompts: [String], to sessionID: UUID, job: JobConfig, manual: Bool, claim: UUID, startedAt: Date
    ) async -> Bool {
        for (index, prompt) in prompts.enumerated().dropFirst() {
            await io.sleep(promptGap)
            let why: String
            var outcome = JobRunRecord.Outcome.failed
            switch await waitForReady(sessionID, job: job, manual: manual, holding: claim) {
            case .ready(.sdk):
                why = "The Manager moved to the SDK runtime"
            case .ready(.terminal(let terminal)):
                // Checked again in the same main-actor turn as the paste.
                if let withdrawn = lockRefusal(sessionID) ?? withdrawal(of: job, manual: manual) {
                    why = withdrawn
                    outcome = .skipped
                    break
                }
                do {
                    try io.send(terminal, prompt + "\n")
                    continue
                } catch {
                    why = "The prompt did not reach the Manager's terminal: \(error)"
                }
            case .withdrawn(let reason):
                why = reason
                outcome = .skipped
            case .gaveUp(let reason):
                why = reason
            }
            let detail = Self.followUpFailure(number: index + 1, of: prompts.count, why: why)
            CrowLog.info("[JobScheduler] Job '\(job.name)': \(detail)")
            onFollowUpNotSent(job.id, JobRunRecord(
                at: Date(), outcome: outcome, sessionID: sessionID, detail: detail, manual: manual,
                runStartedAt: startedAt))
            return false
        }
        return true
    }

    enum FollowUpWait {
        case ready(Route)
        /// The job was deleted, retargeted or disabled.
        case withdrawn(String)
        case gaveUp(String)
    }

    /// Wait for the Manager to be ready for a run's next prompt: idle, and in a
    /// terminal with an empty composer after one settle poll. Stops as soon as the job is
    /// withdrawn.
    func waitForReady(
        _ sessionID: UUID, job: JobConfig, manual: Bool, holding token: UUID
    ) async -> FollowUpWait {
        var waited: TimeInterval = 0
        var settled = false
        var busy = "busy"
        while waited <= Self.followUpWaitLimit {
            if let why = lockRefusal(sessionID) ?? withdrawal(of: job, manual: manual) { return .withdrawn(why) }
            guard let session = manager(sessionID) else {
                return .gaveUp("The Manager session no longer exists")
            }
            switch readiness(session, job: job, holding: token) {
            case .ready(.sdk):
                return .ready(.sdk)
            case .ready(.terminal(let terminal)):
                if settled { return .ready(.terminal(terminal)) }
                settled = true
            case .unavailable(let why):
                return .gaveUp(why)
            case .busy(let what, _):
                settled = false
                busy = what
            }
            await io.sleep(busyPoll)
            waited += busyPoll
        }
        return .gaveUp("The Manager was still \(busy) after \(Self.minutes(waited))")
    }

    // MARK: - Job state (#1709)

    /// A shared fresh-Manager run's state directory and what was restored
    /// into it.
    struct RestoredState {
        let sessionID: UUID
        let devRoot: String
        /// The directory crowd made, held open until the save so its
        /// identity can't be reused; nil for a run resumed after a restart.
        let handle: JobStateDirectoryHandle?
        /// The directory crowd made. A save refuses any other.
        let identity: JobStateDirectoryIdentity
        /// The saved version restored; nil when the job had no state yet.
        let version: String?
        /// The files restored; nil when not known (a run resumed after a
        /// restart), and the store tells an unchanged save apart instead.
        let files: [String: Data]?

        var directory: URL { JobStatePaths.dir(sessionID: sessionID, devRoot: devRoot) }
    }

    /// crowd's record of the run in Manager `sessionID`.
    private func recordURL(_ sessionID: UUID) -> URL {
        JobStateRunRecord.url(sessionID: sessionID, in: recordsDirectory)
    }

    /// Fetch the job's saved state and write it into the run's own
    /// directory, in the folder of the Manager `sessionID` about to open, and
    /// keep a record of the restore in crowd's folder. A job with no state yet
    /// gets an empty directory. Clears out the state of Managers that are gone
    /// first.
    private func restoreState(_ job: JobConfig, sessionID: UUID, devRoot: String) async throws -> RestoredState {
        guard let service = sharedJobs() else { throw SharedJobStoreError.notConfigured }
        pruneStateDirectories(devRoot: devRoot)
        let saved = try await service.loadState(jobID: job.id)
        let files = saved?.files ?? [:]
        let handle: JobStateDirectoryHandle
        do {
            handle = try JobStateDirectory.create(sessionID: sessionID, devRoot: devRoot, files: files)
            try FileManager.default.createDirectory(
                at: recordsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JobStateRunRecord(
                jobID: job.id, jobName: job.name, version: saved?.version, restoredAt: Date(),
                directory: handle.identity
            ).write(to: recordURL(sessionID))
        } catch {
            discardState(sessionID: sessionID, devRoot: devRoot)
            throw error
        }
        CrowLog.info("[JobScheduler] Job '\(job.name)': restored \(files.count) state file(s)"
            + (saved.map { " (version \($0.version.prefix(12)))" } ?? " (none saved yet)"))
        return RestoredState(
            sessionID: sessionID, devRoot: devRoot, handle: handle, identity: handle.identity,
            version: saved?.version, files: files)
    }

    /// The end of a shared fresh-Manager run: wait for the Manager's last
    /// turn to end, then save its state directory over the version the run
    /// restored. Nothing is pushed when nothing changed. A save that fails
    /// (too large, a link, a directory crowd didn't make, another run saved
    /// first, the repo unreachable) is logged, and the next run starts from
    /// the last state that was saved.
    ///
    /// Either way the run is over: its directory and record are removed, so
    /// a later turn in that Manager finds `$CROW_JOB_STATE_DIR` gone rather
    /// than writing state nobody will save.
    private func finishState(_ state: RestoredState, jobID: UUID, jobName: String) async {
        await waitForRunEnd(state.sessionID)
        defer { discardState(sessionID: state.sessionID, devRoot: state.devRoot) }
        let unsaved = "[JobScheduler] Job '\(jobName)': the state of its run in Manager "
            + "\(state.sessionID.uuidString) was not saved"
        let files: [String: Data]
        do {
            // Read without following a link anywhere below the dev root, and
            // only from the directory crowd made: the one the handle holds,
            // or for a resumed run, the one its record names.
            let found: [String: Data]?
            if let handle = state.handle {
                found = try JobStateDirectory.read(sessionID: state.sessionID, devRoot: state.devRoot, made: handle)
            } else {
                found = try JobStateDirectory.read(
                    sessionID: state.sessionID, devRoot: state.devRoot, expecting: state.identity)
            }
            guard let read = found else {
                // A missing directory is not an empty state: saving it would
                // wipe what the job had.
                CrowLog.info("\(unsaved): \(state.directory.path) is gone")
                return
            }
            files = read
        } catch {
            CrowLog.info("\(unsaved): \(Self.describe(error))")
            return
        }
        // Unchanged, as far as this process knows. A resumed run doesn't
        // know what it restored; the store pushes nothing for the same files,
        // and a job with no state that is still empty has nothing to save.
        if let restored = state.files, files == restored {
            CrowLog.info("[JobScheduler] Job '\(jobName)': its state didn't change; nothing to save")
            return
        }
        if state.version == nil, files.isEmpty {
            CrowLog.info("[JobScheduler] Job '\(jobName)': its run left no state; nothing to save")
            return
        }
        guard let service = sharedJobs() else {
            CrowLog.info("\(unsaved): shared jobs are not set up")
            return
        }
        do {
            let version = try await service.saveState(
                jobID: jobID, jobName: jobName, files: files, expected: state.version)
            CrowLog.info("[JobScheduler] Job '\(jobName)': saved \(files.count) state file(s) (version \(version.prefix(12)))")
        } catch {
            CrowLog.info("\(unsaved): \(Self.describe(error))")
        }
    }

    /// Wait until a run's Manager has finished: idle on two polls in a row,
    /// its agent no longer running, or the session gone. Gives up after
    /// `followUpWaitLimit`, and the run's state is saved as it stands then.
    /// Not stopped by the job being disabled: the run already started, and
    /// its state is the run's.
    private func waitForRunEnd(_ sessionID: UUID) async {
        var waited: TimeInterval = 0
        var settled = false
        while waited <= Self.followUpWaitLimit {
            guard let session = manager(sessionID) else { return }
            switch Self.dispatch(for: agentState(of: session)) {
            case .unavailable:
                return
            case .wait:
                settled = false
            case .send:
                if settled { return }
                settled = true
            }
            await io.sleep(busyPoll)
            waited += busyPoll
        }
    }

    /// Finish the saves of shared runs that crowd was stopped in the middle
    /// of. Each one left its record in crowd's folder; its Manager was
    /// restored with the session, and its pane still points at the
    /// directory. Each is saved once that Manager's turn ends, as if the run
    /// had never stopped, or reported unsaved when the record can't be read.
    /// The scheduler calls this once, on its first tick. `skipping`: the
    /// Managers whose run goes on (`resumeRuns`), which saves its state itself.
    func resumeInterruptedSaves(devRoot: String, skipping: Set<UUID> = []) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: recordsDirectory.path) else { return }
        for name in names.sorted() where name.hasSuffix(".json") {
            guard let sessionID = UUID(uuidString: String(name.dropLast(".json".count))),
                  !skipping.contains(sessionID), !pendingState.contains(sessionID) else { continue }
            let record: JobStateRunRecord
            do {
                record = try JobStateRunRecord.load(from: recordURL(sessionID))
            } catch {
                CrowLog.info("[JobScheduler] The state of a shared job's run in Manager \(sessionID.uuidString) "
                    + "was not saved: crowd's record of it is unreadable (\(Self.describe(error)))")
                discardState(sessionID: sessionID, devRoot: devRoot)
                continue
            }
            CrowLog.info("[JobScheduler] Job '\(record.jobName)': its run in Manager \(sessionID.uuidString) "
                + "was cut off by a restart; its state will be saved when that Manager's turn ends")
            guard let state = resumedState(sessionID, devRoot: devRoot) else { continue }
            Task { @MainActor in await self.saveState(state, jobID: record.jobID, jobName: record.jobName) }
        }
    }

    /// The state of a run a previous crowd restored, from crowd's record of it,
    /// held from a prune until it is saved. Nil when there is no readable one.
    func resumedState(_ sessionID: UUID, devRoot: String) -> RestoredState? {
        guard let record = try? JobStateRunRecord.load(from: recordURL(sessionID)) else { return nil }
        pendingState.insert(sessionID)
        return RestoredState(
            sessionID: sessionID, devRoot: devRoot, handle: nil, identity: record.directory,
            version: record.version, files: nil)
    }

    /// Drop a run's state directory and crowd's record of it.
    private func discardState(sessionID: UUID, devRoot: String) {
        JobStateDirectory.remove(sessionID: sessionID, devRoot: devRoot)
        try? FileManager.default.removeItem(at: recordURL(sessionID))
    }

    /// Remove the state of Managers that no longer exist and have no save
    /// pending. Their runs saved what they had when they ended; the shared
    /// repo keeps it. A Manager's own folder is left alone.
    private func pruneStateDirectories(devRoot: String) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: JobStatePaths.managersRoot(devRoot: devRoot).path) else {
            return
        }
        let live = Set(appState.sessions.map(\.id)).union(pendingState)
        for name in names {
            guard let id = UUID(uuidString: name), !live.contains(id) else { continue }
            // A record left in crowd's folder is a run not yet resumed.
            guard !fm.fileExists(atPath: recordURL(id).path) else { continue }
            JobStateDirectory.remove(sessionID: id, devRoot: devRoot)
        }
    }

    // MARK: - Decisions (pure)

    /// What a run does with a Manager in `state`.
    enum Dispatch: Equatable {
        /// Idle: type the prompt now (if nothing else holds it back).
        case send
        /// Busy: wait, or skip once the wait is used up.
        case wait(AgentReadinessState)
        /// It won't take a prompt on its own: fail the run.
        case unavailable(String)
    }

    /// Only `idle` sends. `working`, a pending permission prompt or question,
    /// a launch still settling and a usage limit all pass on their own, so
    /// they wait. An exited agent or a missing pane won't, so they fail.
    nonisolated static func dispatch(for state: AgentReadinessState?) -> Dispatch {
        guard let state else { return .unavailable("The Manager has no agent terminal") }
        switch state {
        case .idle: return .send
        case .working, .waitingPermission, .starting, .usageLimited: return .wait(state)
        case .exited: return .unavailable("The Manager's agent isn't running (its pane is at a shell)")
        }
    }

    /// Why a Claude Code composer in `state` can't take a paste, or nil when
    /// it can. Nil state (an agent whose composer Crow can't read) passes.
    /// One-sided like auto-compact's check: a composer that can't be read
    /// as empty holds the run.
    nonisolated static func composerHold(_ state: ClaudeComposer.State?) -> String? {
        switch state {
        case nil, .empty?: nil
        case .hasInput?: "holding an unsent draft in its composer"
        case .notFound?: "showing a screen other than its prompt box"
        }
    }

    /// A fresh Manager's first prompt. It follows the workspace brief
    /// (``ManagerWorkspaceBrief``), so a slash command isn't at the start of
    /// the message and the harness won't expand it, the hazard
    /// `AutoDispatchController.freshPrompt` works around. A slash command is
    /// wrapped in an instruction to run it; anything else goes as written.
    nonisolated static func freshManagerPrompt(_ prompt: String, jobName: String) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSlashCommand(trimmed) else { return trimmed }
        return ManagerWorkspaceBrief.runSkillCommand(
            reason: "Crow started this Manager for the scheduled job '\(jobName)'.",
            command: trimmed, thenWait: false)
    }

    /// Why a run of `original` must send nothing more, given the job as it is
    /// now (`current`, nil once deleted), or nil when it may go on. A manual
    /// run isn't stopped by `enabled`: Run now fires disabled jobs too.
    nonisolated static func withdrawal(original: JobConfig, current: JobConfig?, manual: Bool) -> String? {
        guard let current else { return "The job was deleted" }
        guard current.target == original.target else { return "The job was retargeted to another Manager" }
        if !manual, !current.enabled { return "The job was disabled" }
        return nil
    }

    /// `/name …` or `/plugin:name …`, not a path such as `/Users/me/brief.md`.
    nonisolated static func isSlashCommand(_ text: String) -> Bool {
        guard text.hasPrefix("/") else { return false }
        let name = text.dropFirst().prefix { !$0.isWhitespace }
        guard let head = name.first, head.isLetter || head.isNumber else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || "-_:.".contains($0) }
    }

    /// The `detail` of a run one of whose prompts never went in.
    nonisolated static func followUpFailure(number: Int, of total: Int, why: String) -> String {
        if number == 1 { return "Nothing was sent: \(why)." }
        return "Prompt \(number) of \(total) was not sent, nor any after it (the ones before it were): \(why)."
    }

    /// How long a scheduled run waits for a busy Manager: `maxBusyWait`, or
    /// one interval when that is shorter, so a wait never runs into the next
    /// scheduled run.
    nonisolated static func busyWaitLimit(for schedule: JobSchedule) -> TimeInterval {
        switch schedule {
        case .interval(let seconds): min(maxBusyWait, TimeInterval(max(0, seconds)))
        case .dailyAt: maxBusyWait
        }
    }

    /// A fresh Manager's name: the job's name and the run's local time, made
    /// unique among `existing` with a ` (2)`, ` (3)`, … suffix.
    nonisolated static func managerName(
        jobName: String, at date: Date, existing: Set<String>, timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return uniqueName("\(baseName(jobName)) \(formatter.string(from: date))", existing: existing)
    }

    /// A job's name as a Manager's, short enough to add to.
    nonisolated static func baseName(_ jobName: String) -> String {
        let trimmed = jobName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "job" : String(trimmed.prefix(200))
    }

    /// `base`, with a ` (2)`, ` (3)`, … suffix when it is taken.
    nonisolated static func uniqueName(_ base: String, existing: Set<String>) -> String {
        guard existing.contains(base) else { return base }
        var n = 2
        while existing.contains("\(base) (\(n))") { n += 1 }
        return "\(base) (\(n))"
    }

    nonisolated static func nonEmptyPrompts(_ job: JobConfig) -> [String] {
        job.prompts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    nonisolated static func describe(_ state: AgentReadinessState) -> String {
        switch state {
        case .idle: "idle"
        case .working: "working on a turn"
        case .waitingPermission: "waiting on a permission prompt or question"
        case .starting: "starting up"
        case .usageLimited: "at its usage limit"
        case .exited: "not running"
        }
    }

    // MARK: - Helpers

    private func withdrawal(of job: JobConfig, manual: Bool) -> String? {
        Self.withdrawal(original: job, current: currentJob(job.id), manual: manual)
    }

    /// Why nothing may be typed into `sessionID`: it is the primary Manager,
    /// locked while deterministic dispatch is on (crow#1805). The run record's
    /// detail, naming the flag.
    private func lockRefusal(_ sessionID: UUID) -> String? {
        guard PrimaryManagerLock.isPrimary(sessionID), primaryLocked() else { return nil }
        return Self.primaryLockedDetail
    }

    /// A run's detail when the primary is locked (crow#1805).
    nonisolated static let primaryLockedDetail =
        PrimaryManagerLock.message("Typing this job's prompt into the primary Manager") + " Nothing was sent."

    func agentState(of session: Session) -> AgentReadinessState? {
        if session.agentRuntime == .sdk {
            // Until crowd has reattached the runners a previous crowd left, a
            // stopped one may only not be known yet.
            guard sdk()?.ready == true else { return .starting }
            return AgentStateReport.runtimeStatus(for: session, appState: appState).agentState
        }
        return AgentReadiness.state(
            AgentStateReport.inputs(for: session, appState: appState, paneCommands: io.paneCommands()))
    }

    private func notRun(
        _ outcome: JobRunRecord.Outcome, _ detail: String, _ error: JobScheduler.RunNowError,
        _ startedAt: Date, _ manual: Bool, sessionID: UUID? = nil, waited: TimeInterval = 0
    ) -> NotRun {
        NotRun(
            record: JobRunRecord(
                at: startedAt, outcome: outcome, sessionID: sessionID,
                waitedSeconds: waited > 0 ? Int(waited.rounded()) : nil,
                detail: detail, manual: manual),
            error: error)
    }

    static func minutes(_ seconds: TimeInterval) -> String {
        seconds < 60 ? "\(Int(seconds))s" : "\(Int((seconds / 60).rounded()))m"
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }

    /// `error` as a clause of a longer sentence: no closing full stop.
    static func sentence(_ error: Error) -> String {
        let text = describe(error)
        return text.hasSuffix(".") ? String(text.dropLast()) : text
    }
}
