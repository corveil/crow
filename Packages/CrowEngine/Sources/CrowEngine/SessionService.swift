import Foundation
import CrowClaude
import CrowCodex
import CrowCore
import CrowCursor
import CrowGit
import CrowGrok
import CrowPersistence
import CrowProvider
import CrowTerminal

/// Bytes captured from one pipe. The reader queue writes; the waiter reads
/// only after `DispatchGroup.wait`, so the lock is just the compiler's
/// happens-before, not a hot path.
private final class PipeBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ data: Data) {
        lock.lock()
        self.data = data
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// Set from the cancellation handler, read from the drain queue.
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func mark() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// Resumes a shell continuation at most once. Launch failure and the exit
/// path can both reach it; a second resume would trap.
private final class ShellResume: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func resume(_ continuation: CheckedContinuation<String, Error>, returning value: String) {
        guard claim() else { return }
        continuation.resume(returning: value)
    }

    func resume(_ continuation: CheckedContinuation<String, Error>, throwing error: Error) {
        guard claim() else { return }
        continuation.resume(throwing: error)
    }

    private func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if resumed { return false }
        resumed = true
        return true
    }
}

/// Thin session orchestrator. Owns session CRUD + persist/hydrate wiring and the
/// shared shell/terminal primitives, and delegates each larger concern to a
/// focused, single-file collaborator (CROW-1113, mirroring the CROW-1094
/// `IssueTracker` split): surfaces/crash recovery, agent launch, Manager
/// lifecycle, agent handoff, review-clone prep, session deletion, scheduled
/// jobs, and analytics. Each collaborator is a `@MainActor` type holding an
/// `unowned` back-reference to this service, reaching the shared **injected**
/// `JSONStore` / `AppState` / `HostBridge` through it (ADR 0012 / #728 — never a
/// throwaway `JSONStore()`), and re-exposes the statics/APIs other modules call
/// through an `extension SessionService { … }` facade so callers don't churn.
@MainActor
public final class SessionService {
    let store: JSONStore

    /// Where Claude's tool env script lives (CROW-1484, ``ClaudeToolEnvScript``):
    /// beside `store.json`, so Crow's app-support dir in production and the
    /// injected temp directory in tests, which `JSONStore` already enforces
    /// (ADR 0012). Never inside a worktree.
    var toolEnvScriptPath: String {
        store.storeURL.deletingLastPathComponent()
            .appendingPathComponent(ClaudeToolEnvScript.fileName).path
    }
    let appState: AppState
    public let telemetryPort: UInt16?
    /// Backend factory for ticket/PR lookups during recovery. Optional so unit-tests
    /// that don't exercise recovery paths needn't construct one. See ADR 0005.
    let providerManager: ProviderManager?
    /// Fresh session aggregate from telemetry.db, used when persisting the
    /// end-of-session analytics snapshot (#690). Optional so unit tests and
    /// telemetry-off launches fall back to the in-memory aggregate.
    let analyticsProvider: (@Sendable (UUID) async -> SessionAnalytics?)?
    /// Crow session IDs with telemetry rows in telemetry.db, driving the
    /// snapshot backfill (#745). Optional so unit tests and telemetry-off
    /// launches make the backfill a no-op.
    let telemetrySessionIDsProvider: (@Sendable () async -> [UUID])?
    /// Windowed per-Manager aggregate from telemetry.db for the weekly usage
    /// bucket (#745; the session id became a parameter in CROW-983, when the
    /// rollup stopped assuming a single Manager). Optional for the same reason.
    let managerUsageProvider: (@Sendable (UUID, Date, Date) async -> SessionAnalytics)?
    /// Drops a session's rows from telemetry.db as part of `deleteSession`
    /// (#772). Injected here rather than at each call site so all three delete
    /// paths — the daemon's `delete-session` handler, the engine-router
    /// fallback, and the auto-cleanup reaper — clean up through one choke
    /// point. Optional: telemetry-off hosts and unit tests pass nil.
    let telemetryDeleteProvider: (@Sendable (UUID) async -> Void)?
    /// Uploads a session's unshipped transcripts before `deleteSession` tears
    /// it down (CROW-1394), through the same choke point as telemetry cleanup
    /// so the CLI, web and reaper deletes all get it. Called while the
    /// session, its worktree and its terminals are still in place. The
    /// provider bounds its own run time; nil on hosts without the collector.
    let logUploadBeforeDeleteProvider: (@Sendable (UUID) async -> Void)?
    /// Host-only affordances (clipboard, editor/terminal launching, hook
    /// notifications). Defaults to a headless no-op so tests and the daemon
    /// need not supply one; the macOS app injects a real `AppHostBridge`.
    let hostBridge: HostBridge
    /// Opens the tmux window for every terminal `prepareTerminal` registers.
    /// Tests replace it to record what each launch path asked for (CROW-1404).
    var terminalRegistrar: TerminalRegistrar = { try SessionService.registerWithTmux($0) }
    /// The pane's live foreground command, read by `launchAgent` before it
    /// types anything (CROW-1540). Tests stub it.
    var paneCommandReader: @MainActor (SessionTerminal) -> String? = { TerminalRouter.paneCurrentCommand($0) }
    /// Types `launchAgent`'s refusal notice into a pane. Tests record it.
    var paneNoticeSender: @MainActor (SessionTerminal, String) -> Void = { TerminalRouter.send($0, text: $1) }
    /// Replaces `SessionSurfaceController.prepareManagerLaunch` (hook config,
    /// folder trust, gateway env) when a Manager is relaunched through
    /// `rebuildAllSurfaces` (CROW-1538). Nil runs the real writes. Tests set
    /// it so a cold start never writes the user's trust stores or MCP bridges,
    /// or resolves the live Manager gateway (ADR 0012).
    var managerLaunchPreparer: (@MainActor (Session, String) -> Void)?
    /// Replaces an SDK Codex work session's launch writes (crow#1872): folder
    /// and hook trust in `$CODEX_HOME/config.toml`, the worktree's
    /// `.codex/hooks.json`, and `AGENTS.md` and the MCP mirror
    /// (`CodexSharedSetup`). Called with the session and its worktree. Nil
    /// runs the real writes. Tests set it so a launch never writes the user's
    /// Codex config (ADR 0012).
    var codexRuntimeLaunchPreparer: (@MainActor (Session, String) -> Void)?
    /// The development root Managers run against: `rebuildAllSurfaces` moves
    /// a shared-cwd extra Manager out of it and a primary saved elsewhere back
    /// to it (CROW-1281, crow#1348), an extra's `--add-dir` is built from it
    /// (CROW-1538), and an SDK Manager's folder is resolved against it. Nil
    /// when none is configured: then nothing is moved.
    ///
    /// Defaults to the live pointer. `crowd` sets it to its own configured
    /// root (`CROW_DEV_ROOT`, `--dev-root` or the pointer; nil when it runs on
    /// its process CWD), the root `ensureManagerSession` creates the primary
    /// in, so every Manager path reads one root. Tests point it at a temp
    /// directory, so a relocation never writes under the user's tree (ADR 0012).
    public var managerDevRoot: () -> String? = { ConfigStore.loadDevRoot() }
    /// The `crow` path a Manager launch bakes into its hook config and hook
    /// ownership snapshot. Production resolves the stable link, which can
    /// create or retarget `{devRoot}/.claude/bin/crow` or
    /// `~/.local/share/crow/bin/crow`. Tests return a fixed path, so a Manager
    /// launch never touches those live links (ADR 0012, CROW-1538 review).
    var managerCrowBinary: () -> String? = {
        ClaudeHookConfigWriter.resolveCrowBinary(devRoot: ConfigStore.loadDevRoot())
    }
    /// The same `crow` path for an agent handoff's hook ownership snapshot.
    /// Tests return a fixed path, so a handoff never touches the live links
    /// either (ADR 0012, crow#1624).
    var handoffCrowBinary: () -> String? = {
        ClaudeHookConfigWriter.resolveCrowBinary(devRoot: ConfigStore.loadDevRoot())
    }
    /// Kills the live windows tagged for a terminal, bound in this process or
    /// not, and returns how many. Used when a surface rebuild moves the primary
    /// Manager's saved agent pane to the development root (crow#1348), so a
    /// window a warm restart would adopt, still running in the old folder,
    /// goes before the new one opens. Tests record it instead, so nothing
    /// reaches tmux (ADR 0012).
    var ownedWindowKiller: @MainActor (SessionTerminal) -> Int = {
        TmuxBackend.shared.killWindows(ownedBy: $0.id)
    }
    /// Tags the pre-CROW-1539 windows a warm surface rebuild can prove
    /// belong to their terminals (CROW-1565), including the old window of a
    /// primary Manager pane the rebuild moves (crow#1348), so the kill above
    /// can find it. Tests record the candidates instead (ADR 0012).
    var legacyWindowMigrator: @MainActor ([TmuxLegacyCandidate]) -> Void = {
        _ = TmuxBackend.shared.migrateLegacyWindows($0)
    }
    /// Called when a Claude auto-mode launch finds
    /// `permissions.blockReadsOutsideWorkingDirectories` on (CROW-1527). The
    /// daemon wires it to the `claudeOutsideReadsBlocked` notification. Nil in
    /// tests and on hosts with no notification channel; the log line is written
    /// either way.
    public var onClaudeOutsideReadsBlocked: (@MainActor (Session, ClaudeOutsideReadsBlock.Finding) -> Void)?
    /// Called when Crow fails a review whose clone was deleted (crow#1921),
    /// with the session and its PR's URL. The daemon wires it to the
    /// `reviewFailed` notification and lets the PR's automatic review start
    /// again. Nil in tests that don't check it.
    public var onReviewFailed: (@MainActor (Session, String?) -> Void)?
    /// Which review clones are in use, being prepared or being removed
    /// (crow#1921). Shared by the review kickoff and the delete.
    let cloneClaims = ReviewCloneClaims()
    /// crowd's SDK runtime supervisor (crow#1618), set once crowd builds it.
    /// A runtime switch stops and starts SDK runners through it (crow#1624).
    /// Nil in the app and in tests that don't switch runtimes.
    public var agentRuntime: (any AgentRuntimeControl)?
    /// This host's last SDK runtime check (`crow agents runtime-status`,
    /// crow#1615), read without running one. A new Codex Manager, job or
    /// review takes the SDK only when it says Codex can start here
    /// (`SDKRuntimeSettings.newSessionRuntime`'s `host`, crow#1875): none of
    /// them can move to a terminal afterwards, since `set-runtime` moves a
    /// Codex work session only (crow#1874). crowd sets it; nil (no
    /// check has run, the app, tests) keeps them in a terminal.
    public var sdkHostStatus: @MainActor () -> AgentRuntimeStatus? = { nil }
    /// Runs this host's SDK runtime check, or joins the one under way, and
    /// returns its answer (the check behind ``sdkHostStatus``, without the
    /// sign-in probe: 20 s at most). crowd sets it; nil-returning elsewhere.
    public var sdkHostCheck: @Sendable () async -> AgentRuntimeStatus? = { nil }

    /// The host check that a default runtime pick reads (crow#1875 review
    /// round 3): ``sdkHostStatus``'s last answer. Before the first check has
    /// answered, it waits for that check, but only when `wanted` is the SDK
    /// and `agent` is one the check holds back
    /// (``SDKRuntimeSettings/needsHostCheck(agent:)``: Codex). Otherwise "not
    /// checked yet" would read as "can't start here", and a Codex Manager,
    /// job or review created right after crowd starts would get a terminal
    /// it can't leave (`set-runtime` moves a Codex work session only,
    /// crow#1874). Claude Code and terminal defaults
    /// never wait.
    public func sdkHost(forDefault wanted: AgentRuntime, agent: AgentKind) async -> AgentRuntimeStatus? {
        if let latest = sdkHostStatus() { return latest }
        guard wanted == .sdk, SDKRuntimeSettings.needsHostCheck(agent: agent) else { return nil }
        return await sdkHostCheck()
    }
    /// crowd's SDK message queue (crow#1631), set with ``agentRuntime``: the
    /// RPCs and the supervisor's turn-ended callback share it. Nil in the app
    /// and in tests that don't queue.
    public var agentQueue: AgentMessageQueue?
    /// Called when the SDK runtime flag is off and Crow couldn't finish moving
    /// a session to the terminal (its runner won't stop, or no terminal could
    /// be opened). The daemon wires it to the `agentRuntimeFallback`
    /// notification (crow#1624). Nil in tests that don't check it.
    public var onRuntimeSwitchProblem: (@MainActor (Session, String) -> Void)?
    /// crowd's SDK event store (#1619), set with ``agentRuntime``: the
    /// receipts an SDK Manager's brief is recorded under, and the recent
    /// conversation an SDK Manager's handoff carries (crow#1634). Nil in the
    /// app and in tests that don't check either.
    public var agentRecords: (any AgentRuntimeRecords)?

    public init(
        store: JSONStore,
        appState: AppState,
        telemetryPort: UInt16? = nil,
        providerManager: ProviderManager? = nil,
        analyticsProvider: (@Sendable (UUID) async -> SessionAnalytics?)? = nil,
        telemetrySessionIDsProvider: (@Sendable () async -> [UUID])? = nil,
        managerUsageProvider: (@Sendable (UUID, Date, Date) async -> SessionAnalytics)? = nil,
        telemetryDeleteProvider: (@Sendable (UUID) async -> Void)? = nil,
        logUploadBeforeDeleteProvider: (@Sendable (UUID) async -> Void)? = nil,
        hostBridge: HostBridge = NoopHostBridge()
    ) {
        self.store = store
        self.appState = appState
        self.telemetryPort = telemetryPort
        self.providerManager = providerManager
        self.analyticsProvider = analyticsProvider
        self.telemetrySessionIDsProvider = telemetrySessionIDsProvider
        self.managerUsageProvider = managerUsageProvider
        self.telemetryDeleteProvider = telemetryDeleteProvider
        self.logUploadBeforeDeleteProvider = logUploadBeforeDeleteProvider
        self.hostBridge = hostBridge
    }

    // MARK: - Collaborators (CROW-1113)
    //
    // Each concern lives in its own file as a `@MainActor` type holding an
    // `unowned` back-ref to this service; `lazy` so it can take that ref to a
    // fully-initialized `self`. The public/internal entry points other modules
    // call stay on `SessionService` as facades (see each collaborator file's
    // `extension SessionService`), so callers don't churn.

    /// Analytics snapshots + Manager weekly usage rollups (CROW-1113).
    lazy var analytics = SessionAnalyticsController(owner: self)

    /// Scheduled-job runs (CROW-317) — worktree + session + clone-on-demand.
    lazy var jobs = JobRunner(owner: self)

    /// Review-session creation (CROW-1113). Clone prep, strips, prompts, and
    /// the `SessionService` facade live in sibling files (CROW-1302).
    lazy var review = ReviewSessionController(owner: self)

    /// Session deletion + orphan-worktree recovery (CROW-1113).
    lazy var deletion = SessionDeletionController(owner: self)

    /// Manager lifecycle + AI-gateway resolution (CROW-1113).
    lazy var manager = ManagerSessionController(owner: self)

    /// Agent launch gate + launchAgent + deferred paste (CROW-1113).
    lazy var launch = AgentLaunchController(owner: self)

    /// Mid-flight agent handoff orchestration (CROW-627; CROW-1113).
    lazy var handoff = AgentHandoffController(owner: self)

    /// Terminal ⇄ SDK runtime switches, keeping the conversation (crow#1624).
    lazy var runtimeSwitch = RuntimeSwitchController(owner: self)

    /// How often each SDK session needs the operator (crow#1812): the input
    /// routers that carry the operator's inputs count them here, and its
    /// snapshots outlive the session. Over this service's store, so its writes
    /// share the one injected `JSONStore` (#728).
    public private(set) lazy var attention = SessionAttentionRecorder(appState: appState, store: store)

    /// Each PR's fix rounds and agent turns (crow#1911), over the same store.
    public private(set) lazy var prRounds = PRRoundHistoryRecorder(appState: appState, store: store)

    /// Session snoozes (crow#1828): the snooze verbs, the operator-message
    /// wake from the input routers, and crowd's 30 s check. crowd wires its
    /// trial flag and starts its loop.
    public private(set) lazy var snooze = SessionSnoozeController(appState: appState, store: store)

    /// tmux surface lifecycle + crash recovery (CROW-1113).
    lazy var surfaces = SessionSurfaceController(owner: self)

    /// Answers Codex's model-migration screen after a launch (CROW-1410).
    lazy var codexStartupPrompts = CodexStartupPromptWatcher(
        onNeedsOperator: { [unowned self] terminalID, reason in
            self.markCodexPromptNeedsOperator(terminalID: terminalID, reason: reason)
        })

    /// Warns when a Claude auto-mode launch blocks outside reads (CROW-1527).
    lazy var claudeOutsideReads = ClaudeOutsideReadsNotifier()

    /// Upgrade the well-known primary Manager session from `.work` (how it was
    /// persisted before `SessionKind.manager` existed) to `.manager`. Returns
    /// `true` when a migration was applied. Pure/`nonisolated` so it can run on
    /// both the in-memory `appState.sessions` and the persisted `store` copy,
    /// and be unit-tested without a live app.
    nonisolated static func migrateLegacyManagerKind(_ sessions: inout [Session]) -> Bool {
        guard let idx = sessions.firstIndex(where: {
            $0.id == AppState.managerSessionID && $0.kind != .manager
        }) else { return false }
        sessions[idx].kind = .manager
        return true
    }

    /// One-time backfill of `reviewAuthor` for legacy review sessions that
    /// predate the field. For each review session missing an author, re-fetch it
    /// from the PR (via the stored `.pr` link) and persist. Runs detached and is
    /// idempotent — after the first fill the value is on disk (CROW-593).
    func backfillReviewAuthors() {
        guard let manager = providerManager else { return }
        let targets: [(id: UUID, url: String)] = appState.sessions.compactMap { session in
            guard session.kind == .review, (session.reviewAuthor ?? "").isEmpty,
                  let link = store.data.links.first(where: {
                      $0.sessionID == session.id && $0.linkType == .pr && !$0.isSecondary
                  })
            else { return nil }
            return (session.id, link.url)
        }
        guard !targets.isEmpty else { return }
        Task { @MainActor in
            for target in targets {
                guard let backend = manager.codeBackend(for: .github),
                      let meta = try? await backend.fetchPRMetadata(prURL: target.url),
                      !meta.author.isEmpty else { continue }
                if let i = appState.sessions.firstIndex(where: { $0.id == target.id }) {
                    appState.sessions[i].reviewAuthor = meta.author
                }
                store.mutate { data in
                    if let i = data.sessions.firstIndex(where: { $0.id == target.id }) {
                        data.sessions[i].reviewAuthor = meta.author
                    }
                }
            }
        }
    }

    // MARK: - Shared shell / provider primitives
    // Cross-concern helpers kept on `SessionService` (rather than a collaborator)
    // because they are `nonisolated`, so they cannot route through a MainActor
    // `lazy` collaborator without a data race. `runShellSync`/`runShellAsync`
    // are the async/sync Process runners the deletion, review-clone, and job
    // paths share; `resolvedCodeProvider` is used by both hydrate and orphan
    // recovery.

    /// Synchronous shell helper safe to call from any thread. Used by
    /// `performDiskCleanup` while running on a detached task.
    ///
    /// Stdout and stderr are drained on background queues *while* the child
    /// runs. Reading only after `waitUntilExit()` deadlocks once the pipe
    /// buffer fills (~64KB on macOS): the child blocks in `write()`, never
    /// exits, and the waiter never reaches the read (CROW-1323). Stdin is
    /// `/dev/null` so a git/gh prompt cannot inherit crowd's TTY and hang.
    nonisolated static func runShellSync(_ args: [String]) throws -> String {
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = args
        process.environment = ShellEnvironment.shared.env
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        let stdout = PipeBuffer()
        let stderr = PipeBuffer()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdout.set(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderr.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        do {
            try process.run()
        } catch {
            // Readers are already blocked on the pipes. Close the write ends
            // so they observe EOF instead of waiting for a child that never
            // started.
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            group.wait()
            throw error
        }
        process.waitUntilExit()
        group.wait()

        let out = String(data: stdout.get(), encoding: .utf8) ?? ""
        let err = String(data: stderr.get(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "SessionService", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: err.isEmpty ? out : err])
        }
        return out
    }

    /// Run `/usr/bin/env <args...>` and return stdout. Marked `nonisolated` and
    /// implemented via `withCheckedThrowingContinuation` + `terminationHandler`
    /// so `await shell(...)` truly suspends the calling task instead of
    /// blocking on `waitUntilExit()`. This is what keeps the main actor free
    /// during review-session kickoff (#404); the prior implementation pinned
    /// every git/gh call to the main thread.
    nonisolated func shell(env: [String: String] = [:], _ args: String...) async throws -> String {
        let resolvedEnv = env.isEmpty
            ? ShellEnvironment.shared.env
            : ShellEnvironment.shared.merging(env)
        return try await Self.runShellAsync(env: resolvedEnv, args: args)
    }

    /// Shared async Process runner.
    ///
    /// Drains stdout and stderr on background queues while the child runs,
    /// and points stdin at `/dev/null`. The old `terminationHandler` read
    /// *after* exit, which deadlocks when the child writes more than the
    /// pipe buffer: it blocks in `write()`, never exits, and the handler
    /// never fires (CROW-1323). The same hang happens if git or gh prompts
    /// on the TTY crowd inherited.
    ///
    /// Cancellation terminates the child. The kickoff serializer's timeout
    /// cancels the task that is awaiting this call; without `terminate()`
    /// the wedged checkout would keep the pipe full after the timeout.
    /// Resumes the continuation exactly once.
    nonisolated static func runShellAsync(env: [String: String], args: [String]) async throws -> String {
        nonisolated(unsafe) let process = Process()
        nonisolated(unsafe) let stdoutPipe = Pipe()
        nonisolated(unsafe) let stderrPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = args
        process.environment = env
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice
        let cancelFlag = CancelFlag()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                let gate = ShellResume()
                let stdout = PipeBuffer()
                let stderr = PipeBuffer()
                DispatchQueue.global(qos: .userInitiated).async {
                    let group = DispatchGroup()
                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        stdout.set(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
                        group.leave()
                    }
                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        stderr.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
                        group.leave()
                    }

                    do {
                        try process.run()
                    } catch {
                        try? stdoutPipe.fileHandleForWriting.close()
                        try? stderrPipe.fileHandleForWriting.close()
                        group.wait()
                        gate.resume(continuation, throwing: error)
                        return
                    }
                    // Cancel can land before `run()` returns, when `isRunning`
                    // is still false and `terminate()` would raise. The flag
                    // closes that window: kill as soon as the process exists.
                    if cancelFlag.isSet, process.isRunning {
                        process.terminate()
                    }
                    process.waitUntilExit()
                    group.wait()

                    if cancelFlag.isSet {
                        gate.resume(continuation, throwing: CancellationError())
                        return
                    }
                    let out = String(data: stdout.get(), encoding: .utf8) ?? ""
                    let err = String(data: stderr.get(), encoding: .utf8) ?? ""
                    if process.terminationStatus == 0 {
                        gate.resume(continuation, returning: out)
                    } else {
                        gate.resume(continuation, throwing: NSError(
                            domain: "SessionService",
                            code: Int(process.terminationStatus),
                            userInfo: [NSLocalizedDescriptionKey: err.isEmpty ? out : err]
                        ))
                    }
                }
            }
        } onCancel: {
            cancelFlag.mark()
            // False before launch (`terminate()` raises) and after exit.
            if process.isRunning { process.terminate() }
        }
    }


    /// Resolve the code provider for a task-only tracker (Jira/Corveil) from the
    /// workspace that owns a worktree (`devRoot/<workspace>/<worktree>`). Returns
    /// `nil` for code-bearing task providers (they follow `provider`), and the
    /// workspace's own code provider otherwise — so a Jira-task + GitLab-code
    /// workspace gets `glab`, not a hardcoded `gh`. Falls back to `.github` when
    /// the workspace can't be resolved.
    public static func resolvedCodeProvider(forTask taskProvider: Provider?, worktreePath: String?) -> Provider? {
        guard taskProvider?.isTaskOnly == true else { return nil }
        guard let worktreePath else { return .github }
        let workspaceName = ((worktreePath as NSString).deletingLastPathComponent as NSString).lastPathComponent
        guard let devRoot = ConfigStore.loadDevRoot(),
              let config = ConfigStore.loadConfig(devRoot: devRoot),
              let ws = config.workspaces.first(where: { $0.name == workspaceName }),
              let codeProvider = Provider(rawValue: ws.provider) else {
            return .github
        }
        return codeProvider
    }


    // MARK: - Terminal Tab Management

    /// A session on the SDK runtime runs its agent in the SDK runner, so no
    /// terminal may start a second one on the same conversation (crow#1624).
    /// It mirrors the supervisor, which won't start a runner beside a live
    /// terminal agent. Only `set-runtime` (and the paths that use it: the
    /// crash fallback, the flag-off move, a handoff) brings a session back to
    /// a terminal, and each stops the runner and sets the runtime first.
    func refuseTerminalAgentOnSDKRuntime(_ session: Session) throws {
        guard session.agentRuntime == .sdk else { return }
        let id = session.id.uuidString
        throw RPCError.invalidParams(
            "Session \(session.name) runs on the SDK runtime, so its agent runs in the SDK runner, not a terminal. "
                + "A session runs one agent: start it with crow start-agent --session \(id), "
                + "or move it to a terminal with crow set-runtime --session \(id) terminal.")
    }

    /// Open a managed agent terminal for a session whose tmux window was pruned
    /// away (CROW-1295) and arm the recovered-terminal launch path, so
    /// `.shellReady` runs `launchAgent` → `autoLaunchCommand` (resume /
    /// `--continue`) instead of re-pasting the original first-launch command.
    ///
    /// Refuses a Manager (`restart-manager` owns that window), a session on
    /// the SDK runtime, a session that already has a managed terminal, and a
    /// session that is not ready to launch. A failed tmux register leaves no
    /// window-less row behind — that row is what made the pane stay on the
    /// previous session.
    @discardableResult
    public func relaunchSessionAgent(sessionID: UUID, devRoot: String) throws -> UUID {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else {
            throw RPCError.invalidParams("session not found")
        }
        guard !session.isManager else {
            throw RPCError.invalidParams("manager sessions relaunch via restart-manager")
        }
        try refuseTerminalAgentOnSDKRuntime(session)
        if appState.terminals(for: sessionID).contains(where: \.isManaged) {
            throw RPCError.invalidParams("session already has a managed terminal")
        }
        guard appState.isReadyToLaunchAgent(session),
              let worktree = appState.primaryWorktree(for: sessionID),
              !worktree.worktreePath.isEmpty else {
            throw RPCError.invalidParams("session has no worktree to launch in")
        }
        guard Validation.isPathWithinRoot(worktree.worktreePath, root: devRoot) else {
            throw RPCError.invalidParams("Terminal cwd must be within the configured devRoot")
        }

        let raw = SessionTerminal(
            sessionID: sessionID,
            name: session.agentKind.displayName,
            cwd: worktree.worktreePath,
            command: nil,
            isManaged: true
        )
        // Seed before register. The sentinel's `.shellReady` can only fire on a
        // later main-actor turn, but it must find readiness + auto-launch
        // membership or `launchAgent` no-ops (the same order `new-terminal` uses).
        appState.terminalReadiness[raw.id] = .uninitialized
        appState.autoLaunchTerminals.insert(raw.id)
        let prepared = prepareTerminal(raw, trackReadiness: true)
        guard prepared.tmuxBinding != nil else {
            appState.terminalReadiness.removeValue(forKey: raw.id)
            appState.autoLaunchTerminals.remove(raw.id)
            throw RPCError.applicationError("could not open a terminal window")
        }
        appState.terminals[sessionID, default: []].append(prepared)
        appState.activeTerminalID[sessionID] = prepared.id
        store.mutate { data in data.terminals.append(prepared) }
        return prepared.id
    }

    /// Add a new plain-shell (unmanaged) terminal tab to a session.
    public func addTerminal(sessionID: UUID) {
        let cwd = appState.primaryWorktree(for: sessionID)?.worktreePath
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        let raw = SessionTerminal(sessionID: sessionID, name: "Shell", cwd: cwd, isManaged: false)
        let terminal = prepareTerminal(raw, trackReadiness: false)
        appState.terminals[sessionID, default: []].append(terminal)
        appState.activeTerminalID[sessionID] = terminal.id
        store.mutate { data in data.terminals.append(terminal) }
    }

    /// Close a non-managed terminal tab. Managed terminals cannot be closed individually.
    public func closeTerminal(sessionID: UUID, terminalID: UUID) {
        guard let terminals = appState.terminals[sessionID],
              let terminal = terminals.first(where: { $0.id == terminalID }),
              !terminal.isManaged else { return }

        appState.terminals[sessionID]?.removeAll { $0.id == terminalID }
        appState.terminalReadiness.removeValue(forKey: terminalID)
        appState.autoLaunchTerminals.remove(terminalID)

        if appState.activeTerminalID[sessionID] == terminalID {
            appState.activeTerminalID[sessionID] = appState.terminals[sessionID]?.first?.id
        }

        store.mutate { data in data.terminals.removeAll { $0.id == terminalID } }

        // Defer the backing destroy so SwiftUI's render pass detaches the
        // terminal surface from the view hierarchy before we kill the tmux
        // window. Destroying while AppKit still holds the view risks a
        // WebKit callback landing on a freed surface (issue #282).
        //
        // Note: single-tick defer is a conservative first attempt. Neither
        // Combine nor DispatchQueue strictly guarantee ordering against the
        // SwiftUI CATransaction commit; if #282 recurs the next step is a
        // two-tick defer (nested `DispatchQueue.main.async`) or moving the
        // destroy to a runloop-quiesce sweep.
        DispatchQueue.main.async {
            TerminalRouter.destroy(terminal)
        }
    }

    /// Rename a terminal tab. Returns `false` if the terminal was not found or the name is invalid.
    @discardableResult
    public func renameTerminal(sessionID: UUID, terminalID: UUID, name: String) -> Bool {
        guard Validation.isValidSessionName(name),
              let idx = appState.terminals[sessionID]?.firstIndex(where: { $0.id == terminalID }) else { return false }
        appState.terminals[sessionID]![idx].name = name
        store.mutate { data in
            if let i = data.terminals.firstIndex(where: { $0.id == terminalID }) {
                data.terminals[i].name = name
            }
        }
        return true
    }

    /// Rename a session. Returns `false` if the session was not found or the name is invalid.
    @discardableResult
    public func renameSession(sessionID: UUID, name: String) -> Bool {
        guard Validation.isValidSessionName(name),
              let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }) else { return false }
        appState.sessions[idx].name = name
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == sessionID }) {
                data.sessions[i].name = name
            }
        }
        syncAgentSessionName(sessionID: sessionID, newName: name)
        return true
    }

    /// Terminals to push a Remote-Control `/rename` into for a worker session:
    /// those launched with `--rc` (tracked in `remoteControlActiveTerminals`).
    /// That's the Claude Code instance whose claude.ai panel label is fixed at
    /// launch. Manager terminals are handled separately by
    /// `agentRenameTargets` (CROW-629) so Cursor/Codex/OpenCode Managers get
    /// `/rename` without being marked RC-active. Pure/`nonisolated` so it can
    /// be unit-tested without a live app.
    nonisolated static func remoteControlRenameTargets(
        terminals: [SessionTerminal],
        rcActiveTerminals: Set<UUID>
    ) -> [SessionTerminal] {
        terminals.filter { rcActiveTerminals.contains($0.id) }
    }

    /// Terminals that should receive an agent `/rename` after a Crow session
    /// rename (CROW-629). Decouples session-title sync from the Remote Control
    /// badge: Managers forward to command-bearing agent terminals when the
    /// agent supports rename (Cursor / Codex / OpenCode have no `--rc` but
    /// still expose `/rename`) — unmanaged Shell tabs (`command == nil`) are
    /// excluded so `/rename` is not pasted into a live shell; workers stay
    /// gated on `remoteControlActiveTerminals` so Claude's claude.ai panel
    /// label keeps syncing. Pure/`nonisolated` for unit tests.
    nonisolated static func agentRenameTargets(
        session: Session,
        terminals: [SessionTerminal],
        rcActiveTerminals: Set<UUID>,
        supportsRename: Bool
    ) -> [SessionTerminal] {
        guard supportsRename else { return [] }
        if session.isManager {
            // Same discriminator RC bookkeeping uses: only terminals that
            // launched an agent carry a `command`. Extra Shell tabs must not
            // receive `/rename` (would run as a bogus shell command).
            return terminals.filter { $0.command != nil }
        }
        return remoteControlRenameTargets(
            terminals: terminals,
            rcActiveTerminals: rcActiveTerminals
        )
    }

    /// After an in-app rename, push the new name to the running agent via its
    /// `/rename` slash command so the agent session title (and, for Claude
    /// `--rc`, the claude.ai Remote Control panel label) stays in sync.
    /// No-op when the agent has no rename surface, the session has no eligible
    /// terminal, or a terminal's surface isn't ready to receive. The name is
    /// already validated (no control characters) by the caller.
    private func syncAgentSessionName(sessionID: UUID, newName: String) {
        // `/rename` is a TUI command. An SDK session's agent has no terminal
        // to type it into, and as a message it would be a prompt (crow#1634).
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              session.agentRuntime != .sdk,
              let slash = AgentRegistry.shared.agent(for: session.agentKind)?
                .sessionRenameSlashCommand(newName: newName) else { return }
        let targets = Self.agentRenameTargets(
            session: session,
            terminals: appState.terminals(for: sessionID),
            rcActiveTerminals: appState.remoteControlActiveTerminals,
            supportsRename: true
        )
        for terminal in targets where TerminalRouter.canSend(terminal) {
            TerminalRouter.send(terminal, text: slash)
        }
    }

    // MARK: - Global Terminal Management


    // MARK: - Session Status

    /// Update a session's status and persist the change.
    private func updateSessionStatus(_ id: UUID, to status: SessionStatus) {
        // Managers stay always-active; never transition them through the
        // review/complete lifecycle.
        guard !appState.isManagerSession(id) else { return }

        if let idx = appState.sessions.firstIndex(where: { $0.id == id }) {
            appState.sessions[idx].status = status
            appState.sessions[idx].updatedAt = Date()
            // Reopened by hand: no longer a failed review (crow#1921).
            if status == .active { appState.sessions[idx].reviewFailure = nil }
        }

        store.mutate { data in
            if let idx = data.sessions.firstIndex(where: { $0.id == id }) {
                data.sessions[idx].status = status
                if status == .active { data.sessions[idx].reviewFailure = nil }
                data.sessions[idx].updatedAt = Date()
            }
        }

        scheduleAnalyticsSnapshot(for: id, status: status)
        if status == .completed || status == .archived { attention.snapshot(sessionID: id) }
    }

    /// Lock or unlock a session to exempt it from (or restore it to) the
    /// retention cleanup reaper (CROW-569 shipped this as "pin"; CROW-573 renamed
    /// it to "lock"). Deliberately leaves `updatedAt` untouched so the retention
    /// clock is preserved — unlocking restores the session's original age-based
    /// eligibility rather than resetting it.
    public func setLocked(id: UUID, locked: Bool) {
        if let idx = appState.sessions.firstIndex(where: { $0.id == id }) {
            appState.sessions[idx].locked = locked
        }
        store.mutate { data in
            if let idx = data.sessions.firstIndex(where: { $0.id == id }) {
                data.sessions[idx].locked = locked
            }
        }
    }

    /// Block or unblock MCP writes into a session (CROW-1562, ADR 0019
    /// CROW-1561 3d). Like `setLocked`, leaves `updatedAt` alone: it is a
    /// setting, not activity, and must not reset the retention clock.
    public func setMCPWritesBlocked(id: UUID, blocked: Bool) {
        if let idx = appState.sessions.firstIndex(where: { $0.id == id }) {
            appState.sessions[idx].mcpWritesBlocked = blocked
        }
        store.mutate { data in
            if let idx = data.sessions.firstIndex(where: { $0.id == id }) {
                data.sessions[idx].mcpWritesBlocked = blocked
            }
        }
    }

    /// Set or clear (nil) the session's merge mode (crow#1817). Stored
    /// whatever the `session.autonomy` flag says; it applies only while the
    /// flag is on for the session (`SessionAutonomy.resolve`).
    public func setAutonomy(id: UUID, autonomy: SessionAutonomy?) {
        let now = Date()
        if let idx = appState.sessions.firstIndex(where: { $0.id == id }) {
            appState.sessions[idx].autonomy = autonomy
            appState.sessions[idx].updatedAt = now
        }
        store.mutate { data in
            if let idx = data.sessions.firstIndex(where: { $0.id == id }) {
                data.sessions[idx].autonomy = autonomy
                data.sessions[idx].updatedAt = now
            }
        }
    }

    /// Set or clear the session's org-goal tag (#696, ADR 0008 follow-up 8).
    /// `nil` clears the tag back to untagged/neutral. The tag feeds
    /// `Session.alignmentWeight`, which is copied onto the analytics snapshot
    /// when the session reaches a terminal status.
    public func setOrgGoal(id: UUID, goal: String?) {
        if let idx = appState.sessions.firstIndex(where: { $0.id == id }) {
            appState.sessions[idx].orgGoal = goal
            appState.sessions[idx].updatedAt = Date()
        }
        store.mutate { data in
            if let idx = data.sessions.firstIndex(where: { $0.id == id }) {
                data.sessions[idx].orgGoal = goal
                data.sessions[idx].updatedAt = Date()
            }
        }
    }

    /// `keepReviewingLabel` is the re-review handoff (CROW-1310): the old
    /// round completes, but `crow:reviewing` stays because the new round
    /// starts immediately. Every other completion of a review session tries
    /// to remove the label, and only succeeds when this viewer added it.
    public func completeSession(id: UUID, keepReviewingLabel: Bool = false) {
        let end: ReviewingLabel.SessionEnd = keepReviewingLabel ? .reReviewHandoff : .completed
        clearReviewingLabel(sessionID: id, end: end)
        updateSessionStatus(id, to: .completed)
    }

    /// Best-effort `crow:reviewing` removal when a review session leaves the
    /// active set. No-op for other kinds, when the toggle is off, and on the
    /// re-review handoff.
    func clearReviewingLabel(sessionID: UUID, end: ReviewingLabel.SessionEnd) {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              session.kind == .review,
              let prURL = appState.links(for: sessionID).first(where: { $0.linkType == .pr })?.url else { return }
        clearReviewingLabel(prURL: prURL, end: end)
    }

    /// URL form used by deletion, which has already copied the PR link out of
    /// state. Still no-ops when the toggle is off or this end keeps the label.
    func clearReviewingLabel(prURL: String, end: ReviewingLabel.SessionEnd) {
        guard ReviewingLabel.shouldClear(on: end, enabled: ReviewingLabelService.isEnabled()) else { return }
        let backend = providerManager?.codeBackend(for: .github)
        Task { await ReviewingLabelService.removeIfViewer(prURL: prURL, backend: backend, enabled: true) }
    }

    public func setSessionInReview(id: UUID) {
        updateSessionStatus(id, to: .inReview)
    }

    public func setSessionActive(id: UUID) {
        updateSessionStatus(id, to: .active)
    }

    // MARK: - Persist Current State

    /// Sync all in-memory state back to the JSON store on disk.
    public func persistState() {
        // Snapshot color-driving hook state so a clean quit (this runs from
        // applicationWillTerminate) captures the final state for relaunch (#367).
        let hookSnapshots = appState.allHookStateSnapshots()
        store.mutate { data in
            data.sessions = appState.sessions
            // Flatten worktrees, links, terminals from dicts
            data.worktrees = appState.worktrees.values.flatMap { $0 }
            data.links = appState.links.values.flatMap { $0 }
            data.terminals = appState.terminals.values.flatMap { $0 }
            data.hookStates = Dictionary(
                uniqueKeysWithValues: hookSnapshots.map { ($0.key.uuidString, $0.value) })

            // Analytics-snapshot quit-race backfill (#690): a terminal status
            // transition spawns the snapshot write asynchronously, so a fast
            // quit can beat it. Backfill synchronously from the in-memory
            // aggregate — but never overwrite an existing snapshot, which is
            // DB-derived and at least as fresh.
            for session in appState.sessions
            where (session.status == .completed || session.status == .archived)
                && !session.isManager {
                let key = session.id.uuidString
                guard data.analyticsSnapshots?[key] == nil,
                      let analytics = appState.existingHookState(for: session.id)?.analytics,
                      !analytics.isEmpty else { continue }
                var snapshots = data.analyticsSnapshots ?? [:]
                snapshots[key] = SessionAnalyticsSnapshot(
                    sessionID: session.id, endedAt: session.updatedAt,
                    status: session.status, analytics: analytics,
                    compactionCount: appState.existingHookState(for: session.id)?
                        .compactionCount ?? 0,
                    wallClockDurationSeconds: session.wallClockDuration,
                    alignmentWeight: session.alignmentWeight,
                    orgGoal: session.orgGoal)
                data.analyticsSnapshots = snapshots
            }
        }
        // Keep the scorecard mirror in sync with any quit-race backfills.
        appState.analyticsSnapshots = store.data.analyticsSnapshots ?? [:]
    }

    // MARK: - Find Claude Binary

    /// Standard search paths for the Claude CLI binary, in priority order.
    public nonisolated static let claudeBinaryCandidates = [
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/claude").path,
        "/usr/local/bin/claude",
        "/opt/homebrew/bin/claude",
    ]

    /// Find the real claude binary, skipping CMUX wrapper.
    static func findClaudeBinary() -> String? {
        let candidates = claudeBinaryCandidates
        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    // MARK: - VS Code Integration

    /// Find the VS Code `code` CLI binary. Pure (no actor state), so `nonisolated`
    /// — the headless daemon calls it off the main actor to gate/launch VS Code.
    public nonisolated static func findVSCodeBinary() -> String? {
        let candidates = [
            "/usr/local/bin/code",
            "/opt/homebrew/bin/code",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/code").path,
        ]
        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    /// Check if VS Code CLI is available and cache the result in AppState.
    public func detectVSCode() {
        appState.vsCodeAvailable = Self.findVSCodeBinary() != nil
    }

    /// Open the primary worktree for a session in VS Code (via the host).
    public func openInVSCode(sessionID: UUID) {
        guard let wt = appState.primaryWorktree(for: sessionID) else { return }
        hostBridge.openInEditor(path: wt.worktreePath)
    }

    /// Open a terminal window at the primary worktree path for a session (via the host).
    public func openTerminal(sessionID: UUID) {
        guard let wt = appState.primaryWorktree(for: sessionID) else { return }
        hostBridge.openTerminalWindow(path: wt.worktreePath)
    }

    // MARK: - Backend dispatch helpers (#198 follow-up)

    /// Register a brand-new SessionTerminal's tmux window and return the row
    /// with its `tmuxBinding` set so the caller can persist it. The Manager
    /// terminal goes through this same path as every other session (#314); for
    /// it, `registerTerminal` pastes the stored `claude` command into the tmux
    /// window directly. If tmux is unavailable or registration fails the row is
    /// returned unbound and simply won't render.
    ///
    /// Pass the row exactly as it will be persisted. Its `command` decides the
    /// window's scroll model through ``SessionTerminal/isAgentSurface(session:)``,
    /// so a caller that launches later must keep `command` and pass
    /// `pasteCommand: false` instead of handing over a command-less copy. A
    /// seeded extra Manager did the latter and was born without
    /// `alternate-screen`, so Claude Code painted into the main buffer and its
    /// earlier history was lost (CROW-1404).
    @MainActor
    func prepareTerminal(
        _ terminal: SessionTerminal, trackReadiness: Bool, pasteCommand: Bool = true
    ) -> SessionTerminal {
        var t = terminal
        let session = appState.sessions.first(where: { $0.id == t.sessionID })
        // CROW-1407: a routed Codex Manager command needs its gateway key
        // exported first. Prepended to the *pasted* text only — `t.command`
        // (persisted, and served by list-terminals/get-state) stays key-free.
        let pasteText = pasteCommand
            ? t.command.map { codexGatewayKeyPrefix(sessionID: t.sessionID, command: $0) + $0 }
            : nil
        let registration = TerminalRegistration(
            id: t.id,
            name: t.name,
            cwd: t.cwd,
            command: pasteText,
            trackReadiness: trackReadiness,
            agentKind: session?.agentKind,
            // Covers the Manager, whose terminal is built without
            // `isManaged` but still runs a repainting agent (ADR-0013).
            agentSurface: t.isAgentSurface(session: session),
            usesAlternateScreen: AgentRegistry.shared.usesAlternateScreen(for: session?.agentKind),
            extraEnv: Self.artifactsEnv(sessionID: t.sessionID, devRoot: managerDevRoot())
        )
        do {
            guard let binding = try terminalRegistrar(registration) else {
                CrowLog.info("[SessionService] tmux not configured; terminal \(t.id) will not render")
                return t
            }
            t.tmuxBinding = binding
            // A pasted agent command is a launch (CROW-1423), recorded once the
            // window exists and the command went into it. `prepareTerminal`
            // always opens a new window, so this is a fresh process even when
            // it restores a pane after a cold start; a warm restart adopts the
            // live window through `adoptTerminal` instead and records nothing.
            if pasteCommand, let command = t.command, let session,
               let agent = AgentRegistry.shared.agent(for: session.agentKind),
               AgentLaunch.commandLaunchesAgent(command, agent: agent) {
                recordLaunchedGateway(
                    sessionID: session.id, agentKind: agent.kind, launchText: command, cwd: t.cwd)
                // The caller stores this row, so it carries the kind (CROW-1540).
                t.launchedAgentKind = agent.kind
            }
            // CROW-1410 / CROW-1527: a pasted Manager launch gets the startup
            // checks. Pass the local row and session: the caller stores the row
            // in `appState.terminals` only after this returns.
            if pasteCommand { armAgentStartupChecks(terminal: t, session: session, command: t.command) }
        } catch {
            CrowLog.info("[SessionService] tmux registerTerminal failed (\(error)); terminal \(t.id) will not render")
        }
        return t
    }

    /// `prepareTerminal`'s default backend: open the window on the shared tmux
    /// server. Nil when tmux isn't configured.
    @MainActor
    static func registerWithTmux(_ r: TerminalRegistration) throws -> TmuxBinding? {
        guard !TmuxBackend.shared.tmuxBinary.isEmpty else { return nil }
        return try TmuxBackend.shared.registerTerminal(
            id: r.id,
            name: r.name,
            cwd: r.cwd,
            command: r.command,
            trackReadiness: r.trackReadiness,
            agentKind: r.agentKind,
            agentSurface: r.agentSurface,
            usesAlternateScreen: r.usesAlternateScreen,
            extraEnv: r.extraEnv
        )
    }
}

/// The window `SessionService.prepareTerminal` asks the terminal backend to
/// open (CROW-1404). Tests swap the backend to see what each launch path
/// asked for.
struct TerminalRegistration: Equatable, Sendable {
    let id: UUID
    let name: String
    let cwd: String
    /// Typed into the window as soon as it opens. Nil when there is nothing
    /// to run or the launch is deferred until the shell is ready (#408).
    let command: String?
    let trackReadiness: Bool
    let agentKind: AgentKind?
    /// ADR-0013 scroll model: true gives the window `alternate-screen on`.
    let agentSurface: Bool
    let usesAlternateScreen: Bool
    let extraEnv: [String: String]
}

/// Opens the window for a ``TerminalRegistration``. Returns nil when no
/// backend is configured; the row is then left unbound and won't render.
typealias TerminalRegistrar = @MainActor (TerminalRegistration) throws -> TmuxBinding?

