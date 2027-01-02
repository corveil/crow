#if canImport(Darwin)
import Darwin
import MachO
#elseif canImport(Glibc)
import Glibc
#endif
import CrowClaude
import CrowCore
import CrowCodex
import CrowGrok
import CrowEngine
import CrowProvider
import CrowGit
import CrowTerminal
import CrowIPC
import CrowPersistence
import CrowUpdate
#if canImport(Network)
import CrowTelemetry
#endif
import Foundation
import Hummingbird
import HummingbirdWebSocket
import NIOCore

/// One-slot box for the `TelemetryService`, so the receiver's `onDataReceived`
/// callback and `SessionService`'s analytics providers — all built before (or
/// alongside) the service itself — can reach it once it exists. MainActor-isolated
/// because that is where every reader already runs, which also makes it `Sendable`
/// without a lock (#772). macOS-only — CrowTelemetry uses Network.framework.
#if canImport(Network)
@MainActor
final class TelemetryHolder {
    var service: TelemetryService?
}
#endif

/// The headless `crowd` daemon: serves Crow's JSON-RPC domain logic and the
/// browser terminal over HTTP + WebSocket, reusing `CrowCore`/`CrowIPC`/
/// `CrowGit`/`CrowPersistence`/`CrowTerminal` verbatim. Also binds the existing
/// Unix socket so the current `crow` CLI can drive it (CROW-581, M0 + M1).
///
/// This file is process bootstrap (`run`, re-exec, log). Automations, poll
/// loops, AppState hydration, flock guards, and CLI parsing live in sibling
/// `CrowDaemon+*.swift` / `DaemonOptions.swift` files (CROW-1279).
public enum CrowDaemon {
    /// Largest WebSocket payload `/rpc` and `/terminal` accept, in bytes.
    ///
    /// Two ceilings, deliberately the same number: the NIO frame decoder's
    /// `maxFrameSize` on the shared upgrade channel (see `run` below), which caps
    /// a single unfragmented frame, and `inbound.messages(maxSize:)` in both
    /// handlers, which caps a message reassembled across continuation frames.
    ///
    /// The frame ceiling is the one that actually bites: `WSCore` size-checks
    /// `maxSize` only while appending *continuation* frames, so a single frame is
    /// never measured against it — and a browser sends one unfragmented frame per
    /// `ws.send()`. With no configuration passed, `maxFrameSize` defaulted to
    /// `1 << 14` and NIO answered anything larger with close 1009 before either
    /// handler saw a byte, no matter what the message ceiling said: every Settings
    /// save failed once `config.json` outgrew ~8 KB, and a >16 KB paste into the
    /// web terminal dropped the socket (CROW-956).
    ///
    /// Matches `SocketServer.maxMessageSize`, so a request's fate does not depend
    /// on whether it arrived over the Unix socket or over `/rpc`.
    static let maxWebSocketFrameSize = 1 << 20

    /// The one WebSocket configuration, shared by `/rpc` and `/terminal`: the
    /// ceiling above (CROW-956), and permessage-deflate, which holds a
    /// compressed message to that same ceiling once inflated.
    static let webSocketConfiguration = WebSocketServerConfiguration(
        maxFrameSize: maxWebSocketFrameSize,
        extensions: [WebSocketDeflate.factory(maxMessageSize: maxWebSocketFrameSize)])

    public static func run(arguments: [String] = CommandLine.arguments) async throws {
        // Before anything can start a process that would inherit it (ADR 0056).
        updateLaunch = UpdateLaunch.take()
        stopWithSupervisor()
        // As it is on disk now, so a later rebuild by hand is noticed.
        let launchedBinary = ActiveBuildLauncher.ownPath().flatMap(BaseBinary.read)
        let options = DaemonOptions.parse(arguments)

        // CROW-1458: every gateway request a Crow-launched agent makes carries
        // `X-Crow-Version` from this build, so a team can see which Crow build
        // each person runs. Installed first, before the board poll's terminal
        // takeover can relaunch an agent.
        let buildInfo = BuildInfoLoader.load(webDir: options.webDir)
            ?? BuildInfo(version: "?", gitSha: "dev", buildDate: "")
        CrowVersionHeader.install(buildInfo)

        // This install's machine id (crow#1821): read `machine.json` and check
        // it against this machine's hardware now, so a copied file is replaced
        // (and logged) at start rather than at the first upload. Local only;
        // nothing is sent unless `machines.identity` is on.
        let machineIdentity = MachineIdentityStore.shared.current()
        log("machine id \(machineIdentity.machineID)")

        // A non-loopback bind doesn't open the web UI to other hosts:
        // `WebAuthGuard` refuses a direct non-loopback peer, password or not. Say
        // so, since whoever chose that bind probably expects it to work.
        if let warning = webAccessBindWarning(host: options.host) { log(warning) }

        // Single-instance guard: refuse to start a SECOND crowd on this socket. A
        // duplicate would skip the unix bind and orphan `crow.sock` when the first
        // exits (the multi-`daemon-run` footgun). Distinct --socket → own lock, so
        // isolated daemons still run (CROW-581).
        guard acquireSingleInstanceLock(socketPath: options.socketPath) else {
            logAndExit("Another crowd is already running on \(options.socketPath) — exiting. "
                + "Only one daemon per socket is allowed (use a distinct --socket for an isolated instance).")
        }

        // Store-writer guard: the socket lock above is keyed to the socket, but
        // `store.json` lives at a fixed app-support path regardless of --socket,
        // so two daemons on DIFFERENT sockets would still both write it — and
        // because every mutate rewrites the whole file, the loser's sessions
        // vanish silently. Lock the store itself (fail closed) so exactly one
        // crowd may write it, whatever --socket each was launched with (#759).
        let storeDirectory = JSONStore.defaultDirectory
        guard acquireStoreWriterLock(storeDirectory: storeDirectory) else {
            logAndExit("FATAL: another process already holds the store writer lock for "
                + "\(storeDirectory.path) — refusing to start. Only ONE crowd may write store.json, "
                + "regardless of --socket. Stop the other daemon first (a second writer silently "
                + "clobbers every session the first one knew about).")
        }

        log("started: pid \(getpid()); socket \(options.socketPath); store \(storeDirectory.appendingPathComponent("store.json").path)")
        if let warning = options.unconfiguredDevRootWarning { log(warning) }

        // An update cut short is finished here, and a build on trial checks
        // that it can read the state, both before any of it is opened.
        recoverUpdate()
        await checkStateOnTrial(options, storeDirectory: storeDirectory, build: buildInfo)

        let store = JSONStore()
        let git = GitManager()
        let appState = await seedAppState(from: store)
        // Apply config-derived AppState fields (rc, auto-permission modes, board
        // filters) before anything reads them — the board poll's first takeover
        // rebuilds the Manager terminal from `remoteControlEnabled` (CROW-581).
        await applyConfigToAppState(appState, devRoot: options.devRoot)

        log(webAccessStartupLine(config: ConfigStore.loadConfig(devRoot: options.devRoot)))

        // Register coding agents in the daemon's own AgentRegistry so
        // `list-agents` (and future launch gating) answer locally, with the
        // desktop app down. Mirrors the app's registration; both hosts read the
        // same store-backed binary overrides (CROW-581, M-B).
        await registerAgents(devRoot: options.devRoot)

        // Ask the installed `codex` whether its hook engine honors
        // `async: true` before the per-worktree hook writer starts running
        // (CROW-999). Fail-closed: no Codex, no binary, a hang, or an
        // unreadable banner all leave hooks registered synchronously, which
        // every Codex build handles. Probed once here — like agent
        // availability — so upgrading `codex` under a running `crowd` needs a
        // restart to take effect. Bounded by the probe's own 3s timeout.
        var codexAsyncHooks = CodexVersionProbe.AsyncHookSupport.unsupported
        if let codexBinary = AgentRegistry.shared.agent(for: .codex)?.findBinary() {
            codexAsyncHooks = await CodexVersionProbe.probe(binaryPath: codexBinary)
            log("Codex hooks: \(codexAsyncHooks.logLine)")
            // The same banner gates the `.review` Auto-review keys (CROW-1406):
            // fail-closed, so an unreadable or older Codex keeps the review's
            // human-gated launch rather than risk a config error at startup.
            let codexAutoReview = CodexVersionProbe.autoReviewSupported(codexAsyncHooks.detected)
            log("Codex: \(CodexVersionProbe.autoReviewLogLine(codexAsyncHooks.detected))")
            // Re-register Codex with an async-aware per-worktree hook writer.
            // The initial `registerAgents` registration ran *before* the probe
            // (it needs the registered agent to resolve the binary), with the
            // sync-safe default; now that the verdict is in, replace the agent so
            // `writeHookConfig` emits `async` for `PostToolUse` where the installed
            // Codex honors it (>= 0.148.0). `registerKnown` updates in place —
            // `agent(for:)` returned non-nil only because Codex is available, so
            // re-registering `available: true` preserves that (CROW-1060).
            AgentRegistry.shared.registerKnown(
                OpenAICodexAgent(
                    hookConfigWriter: CodexHookConfigWriter(
                        asyncHooksSupported: codexAsyncHooks.supported),
                    autoReviewSupported: codexAutoReview,
                    skillsOverride: codexSkillsOverride),
                available: true)
        }

        // Ask the installed `grok` for its version (CROW-1572). Grok Build 2.x
        // (the unified build) opens a bare interactive TUI in Auto-review, a
        // classifier mode, so on 2.x every launch with Crow Auto off carries
        // `--permission-mode default` to stay human-gated. Fail-closed: no
        // Grok, no binary, a hang, or an unreadable banner keep today's 1.x
        // launch line. `launchBinary()` (discovery's verified path) rather
        // than `findBinary()`, because `grok` collides with
        // `superagent-ai/grok-cli` and discovery may have probed past an
        // impostor. Probed once at boot, like the Codex probe above.
        if let grokBinary = AgentRegistry.shared.agent(for: .grok)?.launchBinary() {
            let grokPin = await GrokVersionProbe.probe(binaryPath: grokBinary)
            log("Grok: \(grokPin.logLine)")
            if grokPin.pinsAskMode {
                // Same in-place re-registration as Codex: `agent(for:)` was
                // non-nil only because Grok is available.
                AgentRegistry.shared.registerKnown(
                    GrokAgent(pinAskPermissionMode: true), available: true)
            }
        }

        // A build on trial goes no further until the supervisor commits it:
        // everything below writes outside Crow's state or acts on sessions.
        await holdOnTrial(options, store: store, build: buildInfo)

        // Refresh the dev-root scaffold — bundled skills, CLAUDE.md,
        // settings.local.json, .claude/bin symlinks — on every launch, the way
        // the retired app's `AppDelegate.launchMainApp` used to (#766). Runs
        // AFTER `registerAgents` (the per-agent branches gate on the registry
        // and on `BinaryOverrides`) and synchronously BEFORE `startBoardPoll`,
        // whose first tick calls `ensureManagerSession` — so the Manager agent
        // sees `.claude/skills/` on first paint. Bounded by
        // `Scaffolder.corveilInstallTimeout` in the worst case.
        let scaffoldWarning = LaunchScaffold.run(
            devRoot: options.devRoot,
            configured: options.devRootConfigured)
        await MainActor.run { appState.corveilSkillInstallWarning = scaffoldWarning }

        // Repair hook blocks left dangling by an earlier build (#897). Must run
        // AFTER `LaunchScaffold.run` (which re-points `.claude/bin/crow`, the
        // path repairs are written with) and after `seedAppState` above (whose
        // sessions decide what is still live), but BEFORE `startBoardPoll` —
        // its first tick runs `ensureManagerSession`, the Manager's own hook
        // writer.
        await LaunchScaffold.repairStaleHooks(
            devRoot: options.devRoot, configured: options.devRootConfigured, appState: appState)

        // What a deleted session's folder left behind when crowd stopped before
        // all its files were gone. In the background: nothing waits for it.
        if options.devRootConfigured { WorktreeTrash(devRoot: options.devRoot)?.removeLeftovers() }

        // Providers back both the board tracker (M-C) and the spawn engine
        // (M-E2). Zero-config at construction — it reads gh/glab/config lazily.
        let providerManager = ProviderManager()

        // Boards: the daemon owns the ticket/review read layer so those panels
        // work with the app down (CROW-581, M-C). IssueTracker polls the
        // providers — its Timer needs a RunLoop.main the headless daemon doesn't
        // run, so we drive it with an explicit async tick (`startBoardPoll`)
        // instead of `tracker.start()`.
        let tracker: IssueTracker = await MainActor.run {
            let tracker = IssueTracker(appState: appState, providerManager: providerManager, store: store)
            // Once per store, and before the first poll reads a PR's label
            // (crow#1977).
            tracker.migrateMergeSettings(config: ConfigStore.loadConfig(devRoot: options.devRoot))
            return tracker
        }
        // Fan-out hub for server-initiated `changed` nudges over `/rpc`, so
        // connected clients re-fetch on state change instead of polling
        // (CROW-581, M-D).
        let eventHub = EventHub()

        // The Agent SDK runtime host check (crow#1615): is the bundle there, and
        // do this host's node and claude run it? First run further down, off
        // the startup path; re-run on `configReloaded`.
        let agentRuntimeStatus = AgentRuntimeStatusService(log: { CrowLog.info("[crowd] \($0)") })
        // Claude sign-in and account status for SDK sessions (crow#1616). Runs
        // only `claude auth` and the runtime's probe; it never reads a
        // credential. A config reload can add or move a workspace's
        // CLAUDE_CONFIG_DIR, so it drops the status cache.
        let claudeAuth = ClaudeAuthService(
            host: .live(devRoot: options.devRoot),
            push: { frame in await eventHub.broadcast(frame) },
            log: { CrowLog.info("[crowd] \($0)") })

        // The SDK runtime flag reconciler (crow#1624) needs the session service
        // and the runner supervisor, built further down; armed once the
        // supervisor has reattached its runners.
        let sdkFlagReconciler = ConfigReloadHook()

        // Live-reload the store so the web UI reflects the desktop app's writes
        // (new sessions/status/terminals/links) without a daemon restart.
        startStoreReloadPoll(
            store: store, appState: appState, eventHub: eventHub, devRoot: options.devRoot,
            onConfigReloaded: {
                agentRuntimeStatus.refreshInBackground()
                Task { await claudeAuth.invalidate() }
                // What a session's mode picker offers follows the choice
                // behind OpenCode's Auto (crow#2039).
                Task { @MainActor in
                    if let config = ConfigStore.loadConfig(devRoot: options.devRoot) { appState.applyAgentConfig(config) }
                }
                sdkFlagReconciler.fire()
            })

        // Terminal cockpit (tmux). Optional — RPC still works without tmux, but
        // the terminal handlers (new-terminal/close-terminal) and `/terminal`
        // then return an error / are disabled.
        let cockpit = TerminalCockpit(devRoot: options.devRoot)
        if cockpit == nil {
            log("WARNING: tmux not found; /terminal + terminal RPC disabled (set CROW_TMUX to override)")
        }

        let tuiHooks: TuiTmuxHooks = {
            guard let cockpit else { return .noop }
            return TuiTmuxHooks(
                displayMessage: { target, format in
                    try cockpit.controller.displayMessage(target: target, format: format)
                },
                capturePane: { target, linesBack in
                    try cockpit.controller.capturePane(target: target, linesBack: linesBack, escapes: false)
                }
            )
        }()
        let tuiRecorder = TuiRecorder(tmux: tuiHooks, eventHub: eventHub)
        tuiRecorder.boot()

        // Telemetry (#772). The OTLP receiver uses Network.framework and is
        // macOS-only; on Linux crowd runs without per-session analytics.
        // Built BEFORE SessionService because the service captures
        // `telemetryPort` (the `OTEL_*` env prefix Claude Code needs) and the
        // analytics providers at init. Enable/port are read once here — changing
        // them needs a daemon restart.
        #if canImport(Network)
        let telemetryConfig = ConfigStore.loadConfig(devRoot: options.devRoot)?.telemetry
            ?? TelemetryConfig()
        // The `onDataReceived` callback resolves through a holder the init fills
        // in afterwards (the app used `self.telemetryService` for the same reason).
        let telemetryHolder = TelemetryHolder()
        // Create AND start before deriving `telemetryPort`: `start()` is where the
        // database opens and the listener comes up. Starting later would leave a
        // window where the port is already baked into every agent launch (exporting
        // at a dead endpoint) and the holder answers queries against an unopened DB.
        var startedTelemetry: TelemetryService?
        if telemetryConfig.enabled {
            do {
                let service = try TelemetryService(
                    port: telemetryConfig.port,
                    onDataReceived: { sessionID in
                        Task { @MainActor in
                            guard let service = telemetryHolder.service else { return }
                            if appState.isManagerSession(sessionID) {
                                // A Manager never ends, so its live aggregate is
                                // the current ISO week, not lifetime — the same
                                // row the Scorecard's Manager Usage card shows
                                // (CROW-1439).
                                let calendar = ManagerWeeklyUsage.weekCalendar()
                                if let week = ManagerWeeklyUsage.week(containing: Date(), calendar: calendar) {
                                    let analytics = await service.analytics(
                                        for: sessionID, receivedBetween: week.start, end: week.end)
                                    appState.applyLiveManagerWeek(
                                        analytics, for: sessionID, weekStart: week.start, calendar: calendar)
                                }
                            } else {
                                let analytics = await service.analytics(for: sessionID)
                                appState.hookState(for: sessionID).analytics = analytics
                            }
                            appState.telemetryCaptureStatus = TelemetryCaptureStatus(
                                sessionCount: max(appState.telemetryCaptureStatus?.sessionCount ?? 0, 1),
                                lastReceivedAt: Date())
                        }
                    })
                // Publish before `start()` so the first datapoint can't arrive to an
                // empty holder; cleared again below if the start throws.
                await MainActor.run { telemetryHolder.service = service }
                try await service.start()
                startedTelemetry = service
            } catch {
                log("WARNING: telemetry receiver unavailable on port \(telemetryConfig.port) "
                    + "(\(error)) — per-session analytics will not be collected")
                await MainActor.run { telemetryHolder.service = nil }
            }
        }
        let telemetry = startedTelemetry
        // nil when telemetry is off OR the receiver never came up: without a live
        // receiver the `OTEL_*` exporter vars would point at a closed port.
        let telemetryPort: UInt16? = telemetry.map(\.port)
        #else
        let telemetryPort: UInt16? = nil
        #endif

        // The session-log collector (CROW-1056): the 5-minute poll below and
        // SessionService's delete path share it, so a delete gets one last
        // upload pass under the same rules as a tick (CROW-1394).
        let logSyncCollector = LogSyncCollector(
            devRoot: options.devRoot, devRootConfigured: options.devRootConfigured)

        // Host the real SessionService so the daemon can spawn Manager (and
        // later review/job) workspaces headlessly with the app down (ADR 0007;
        // CROW-581, M-E2). It drives tmux through the process-global
        // `TmuxBackend.shared`, which we point at the SAME server the web
        // terminal (`TerminalCockpit`) uses so spawned windows appear there.
        // `wireTerminalReadiness` arms the callback that launches the agent once
        // its tmux window is ready. No tmux → no spawning (nil; spawn RPCs keep
        // forwarding / erroring).
        // `autoRespond` backs quick-action's local path AND (standalone) the
        // auto-respond-to-PR-transition automation. Built alongside SessionService
        // because both need a live cockpit to have a terminal to send to. Manual
        // quick-actions bypass the AutoRespondSettings toggles; the automation
        // path honors them, so read them fresh from config (CROW-581, M-E).
        let sessionService: SessionService?
        let autoRespond: AutoRespondCoordinator?
        (sessionService, autoRespond) = await MainActor.run { () -> (SessionService?, AutoRespondCoordinator?) in
            guard let cockpit else { return (nil, nil) }
            TmuxBackend.shared.configure(
                tmuxBinary: cockpit.controller.tmuxBinary,
                socketPath: cockpit.controller.socketPath,
                crowBinDir: (options.devRoot as NSString).appendingPathComponent(".claude/bin"))
            // The four telemetry closures resolve through the holder rather than
            // capturing `telemetry` directly, so they stay correct (and nil-safe)
            // whether or not the receiver was created (#772).
            #if canImport(Network)
            let analyticsProvider: @Sendable (UUID) async -> SessionAnalytics? = { id in
                await MainActor.run { telemetryHolder.service }?.analytics(for: id)
            }
            let telemetrySessionIDsProvider: @Sendable () async -> [UUID] = {
                await MainActor.run { telemetryHolder.service }?.sessionIDs() ?? []
            }
            // Per-Manager since CROW-983: the id is a parameter, so every
            // Manager is metered rather than only the well-known primary.
            let managerUsageProvider: @Sendable (UUID, Date, Date) async -> SessionAnalytics = { id, start, end in
                await MainActor.run { telemetryHolder.service }?
                    .analytics(for: id, receivedBetween: start, end: end)
                    ?? SessionAnalytics()
            }
            let telemetryDeleteProvider: @Sendable (UUID) async -> Void = { id in
                await MainActor.run { telemetryHolder.service }?.deleteSessionData(for: id)
            }
            #else
            let analyticsProvider: (@Sendable (UUID) async -> SessionAnalytics?)? = nil
            let telemetrySessionIDsProvider: (@Sendable () async -> [UUID])? = nil
            let managerUsageProvider: (@Sendable (UUID, Date, Date) async -> SessionAnalytics)? = nil
            let telemetryDeleteProvider: (@Sendable (UUID) async -> Void)? = nil
            #endif
            // Deleting a session first uploads what it hasn't shipped (CROW-1394).
            let logUploadBeforeDeleteProvider: @Sendable (UUID) async -> Void = { id in
                await logSyncCollector.uploadBeforeDelete(sessionID: id, appState: appState)
            }
            let service = SessionService(
                store: store, appState: appState,
                telemetryPort: telemetryPort,
                providerManager: providerManager,
                analyticsProvider: analyticsProvider,
                telemetrySessionIDsProvider: telemetrySessionIDsProvider,
                managerUsageProvider: managerUsageProvider,
                telemetryDeleteProvider: telemetryDeleteProvider,
                logUploadBeforeDeleteProvider: logUploadBeforeDeleteProvider,
                hostBridge: NoopHostBridge())
            // Every Manager path reads crowd's own configured root, the one
            // `ensureManagerSession` creates the primary in: the takeover
            // moves a primary saved anywhere else back to it (crow#1348), and
            // extra and SDK Managers resolve their folders against it. Nil on
            // the process-CWD fallback, so nothing is moved there.
            let managerDevRoot: String? = options.devRootConfigured ? options.devRoot : nil
            service.managerDevRoot = { managerDevRoot }
            service.wireTerminalReadiness()
            let coordinator = AutoRespondCoordinator(
                appState: appState, providerManager: providerManager,
                settingsProvider: {
                    ConfigStore.loadConfig(devRoot: options.devRoot)?.autoRespond ?? AutoRespondSettings()
                },
                reviewInstructionsProvider: { slug in
                    ConfigStore.loadConfig(devRoot: options.devRoot)?
                        .workspace(forRepoSlug: slug)?.reviewInstructions
                },
                // An SDK review's re-review carries the policy-rendered skill (crow#1635).
                reviewBlockingProvider: { slug in
                    ConfigStore.loadConfig(devRoot: options.devRoot)?
                        .workspace(forRepoSlug: slug)?.effectiveReviewBlockingSeverities
                        ?? ReviewSeverity.defaultBlocking
                },
                // CROW-1544: the conflict prompt follows the session's PR update
                // strategy, resolved the same way auto-rebase resolves it.
                prUpdateStrategyProvider: { [appState] sessionID in
                    PRUpdateStrategyResolver.strategy(
                        forSessionID: sessionID, appState: appState,
                        config: ConfigStore.loadConfig(devRoot: options.devRoot), devRoot: options.devRoot)
                },
                // The modernize prompt names /crow-catch-up's SKILL.md by its
                // absolute path (crow#1811).
                devRoot: options.devRoot)
            // Each verdict the agent is prompted to fix is a fix round of its
            // PR (crow#1911).
            coordinator.onFixPrompted = { [prRounds = service.prRounds] prURL, verdict in
                prRounds.recordFix(prURL: prURL, verdict: verdict)
            }
            return (service, coordinator)
        }

        // One rebuild entry point (#767), shared by the launch startup below, the
        // hourly poll, and the `rebuild-scorecard` RPC: backfill snapshots for
        // sessions recorded before snapshotting existed, recompute the ungraded
        // Manager weekly rollups, and refresh the capture-status line. Wrapped in
        // a single-flight `ScorecardRebuilder` so overlapping callers await one
        // rebuild instead of racing (the RPC never reports success for skipped
        // work, and `isRebuildingScorecard` can't clear mid-run — #781). Nil when
        // telemetry is off.
        let rebuildScorecard: (@MainActor @Sendable () async -> Void)?
        #if canImport(Network)
        if let telemetry, let sessionService {
            let rebuilder = await MainActor.run {
                ScorecardRebuilder {
                    appState.isRebuildingScorecard = true
                    defer { appState.isRebuildingScorecard = false }
                    await sessionService.backfillAnalyticsSnapshots()
                    await sessionService.refreshManagerUsage()
                    appState.telemetryCaptureStatus = await telemetry.captureStatus()
                }
            }
            rebuildScorecard = { await rebuilder.rebuild() }
        } else {
            rebuildScorecard = nil
        }

        // The rest of the telemetry startup, deferred until SessionService exists to
        // drive it. Order mirrors the app's: backfill BEFORE pruning, so sessions
        // whose rows are about to age out still produce a snapshot (#745). The
        // hourly poll keeps the current week's Manager rollup and the capture line
        // moving — the app refreshed only at launch, fine for a process restarted
        // daily but not for a daemon that runs for weeks (#767).
        //
        // The index build comes first so the rebuild reads through it. Nothing on
        // the startup path awaits this task: the first launch on an existing
        // database holds the telemetry actor for as long as the build takes.
        if let telemetry {
            let retentionDays = telemetryConfig.retentionDays
            Task {
                await telemetry.buildQueryIndexes()
                guard let rebuildScorecard else { return }
                await rebuildScorecard()
                await telemetry.pruneOldData(retentionDays: retentionDays)
            }
            if let rebuildScorecard { startScorecardPoll(rebuild: rebuildScorecard) }
        }
        #else
        rebuildScorecard = nil
        #endif

        // The SDK runtime's event store (CROW-1619), beside store.json: one
        // store every consumer below holds. Its file opens now when the
        // runtime is on or an earlier run left the file, else before the
        // first SDK runner starts (crow#1677). Pruned now and every 10
        // minutes, keeping only sessions store.json still has.
        let agentEventStore = await AgentEventStoreHost.start(
            directory: storeDirectory,
            sdkRuntimeEnabled: ConfigStore.loadConfig(devRoot: options.devRoot)?.sdkRuntime.enabled ?? false,
            liveSessionIDs: { store.data.remainingSessionIDs },
            log: { log($0) })
        // Live SDK session events for the browsers that follow a session
        // (crow#1620): committed events fan out per session over `/rpc`.
        let agentEventHub = AgentEventHub(
            store: agentEventStore.store,
            authorize: { session in
                try await AgentEventsRPC.authorize(session, store: agentEventStore.store, appState: appState)
            },
            log: { CrowLog.info("[crowd] \($0)") })
        // The runner's events go to the store in batches; each commit acks the
        // runner, then reaches the hub. The sink opens the store's file before
        // the supervisor starts a runner, which is refused when it can't.
        // After the hub, the committed assistant messages' links become the
        // session's secondary links (crow#1757). Stored events only, so a
        // runner's replay after a restart captures nothing twice.
        let agentRuntimeSink = StoreAgentRuntimeEventSink(
            store: agentEventStore.store, log: { CrowLog.info("[crowd] \($0)") },
            publish: { session, events in
                await agentEventHub.publish(session: session, events: events)
                let texts = SecondaryLinkCaptureService.assistantTexts(in: events.map(\.event))
                guard !texts.isEmpty else { return }
                await MainActor.run {
                    _ = SecondaryLinkCaptureService.capture(
                        texts: texts, sessionID: session, appState: appState, store: store)
                }
            })

        // The SDK runtime supervisor (crow#1618): each SDK session's agent runs
        // in a detached runner under `~/.local/share/crow/rt/` that outlives
        // this process. crowd's exit only closes the connections.
        let agentRuntimeSupervisor = AgentRuntimeSupervisor(
            directory: .live,
            host: LiveAgentRunnerHost(
                findExecutable: { ShellEnvironment.shared.findExecutable($0) },
                log: { CrowLog.info("[crowd] \($0)") }),
            sink: agentRuntimeSink,
            sessions: .live(
                appState: appState, store: store, sessionService: sessionService,
                telemetryPort: telemetryPort, devRoot: options.devRoot, eventHub: eventHub,
                autoRespond: autoRespond, agentEvents: agentEventHub,
                agentEventStore: agentEventStore.store),
            tools: { await AgentRuntimeSupervisor.liveTools(status: agentRuntimeStatus, harness: $0) },
            crowdVersion: buildInfo.version,
            // Codex sessions' plan windows, for the runtime status (crow#1875).
            codexUsage: agentRuntimeStatus.codexUsage,
            log: { CrowLog.info("[crowd] \($0)") })
        // Restart recovery (crow#1625): a session whose runner is gone has what
        // it left open settled, is resumed by id, and its cut turn continued.
        // It reads the event store, and runs with or without tmux.
        let agentRuntimeRecovery = AgentRuntimeRecovery(
            store: agentEventStore.store, runtime: agentRuntimeSupervisor,
            environment: .live(devRoot: options.devRoot, appState: appState),
            published: { session, events in await agentEventHub.publish(session: session, events: events) })
        await agentRuntimeSupervisor.onUnexpectedExit { await agentRuntimeRecovery.runnerExited(session: $0) }
        // SDK sessions' status (#1621): derived from the event store's
        // projections and the runners, written where every reader of
        // `activity` and attention already looks. Re-derived on every
        // committed batch, at the cold load, and whenever a runner changes
        // state; `changed` goes out at most once a second. Nothing is
        // published until the supervisor has reattached the runners a
        // previous crowd left and the store's rows are loaded: before either,
        // a session would flash a wrong state and re-fire its notifications.
        let runtimeEventStore = agentEventStore.store
        let runtimeStatus = await MainActor.run {
            RuntimeSessionStatusPublisher(
                appState: appState, store: store,
                runnerPhase: { RuntimeRunnerPhase(agentRuntimeSupervisor.runnerInfo(session: $0)) },
                broadcast: CoalescedBroadcast { await eventHub.broadcast() },
                waitFor: [.runners, .coldLoad],
                log: { log($0) })
        }
        agentRuntimeSupervisor.board.observe { id in
            Task { @MainActor in runtimeStatus.refresh(sessionID: id) }
        }
        Task.detached { await RuntimeSessionStatusPublisher.follow(runtimeEventStore, publisher: runtimeStatus) }
        // "Needs you" asks and their waits (crow#1812), from the same batches.
        if let attention = await MainActor.run(body: { sessionService?.attention }) {
            Task.detached { await SessionAttentionRecorder.follow(runtimeEventStore, recorder: attention) }
        }
        // Each PR's agent turns per side (crow#1911), from the same batches,
        // and once more when a session is deleted.
        if let prRounds = await MainActor.run(body: { () -> PRRoundHistoryRecorder? in
            sessionService?.prRounds.events = runtimeEventStore
            return sessionService?.prRounds
        }) {
            Task.detached { await PRRoundHistoryRecorder.follow(runtimeEventStore, recorder: prRounds) }
        }
        // Reattach to the runners a previous crowd left, then recover the
        // sessions whose runner didn't survive. Off the startup path (a runner
        // that doesn't answer takes up to 5 s), but started before the board
        // poll. Status publishing starts between the two (once the cold load
        // is in too): a session whose runner died reads `exited` until
        // recovery settles and resumes it.
        // Runtime switches stop and start runners through it (crow#1624).
        // An SDK Manager's brief is recorded in the event store's receipts,
        // and its handoff reads its recent conversation there (crow#1634).
        await MainActor.run {
            sessionService?.agentRuntime = agentRuntimeSupervisor
            sessionService?.agentRecords = runtimeEventStore
            // A new Codex Manager, job or review takes the SDK only where the
            // host check says Codex starts (crow#1875): its last answer, and
            // before the first one, a default that wants the SDK waits for it.
            sessionService?.sdkHostStatus = { agentRuntimeStatus.latest }
            sessionService?.sdkHostCheck = { await agentRuntimeStatus.status() }
        }
        // Scheduled jobs on the SDK runtime (crow#1633): one turn per prompt,
        // read from the event store's turns and receipts. It needs the store
        // and the job scheduler's SessionService (tmux). Each committed batch
        // that ends a turn pokes it, so the next prompt goes out once the
        // store has the last one's end. It sends nothing until the runners a
        // previous crowd left are reattached and recovery has run.
        let sdkJobRunner: SDKJobRunner? = await MainActor.run { () -> SDKJobRunner? in
            guard let sessionService else { return nil }
            return SDKJobRunner(
                appState: appState, runtime: agentRuntimeSupervisor, store: runtimeEventStore,
                complete: { sessionService.completeSession(id: $0) })
        }
        if let sdkJobRunner {
            Task.detached { await SDKJobRunner.follow(runtimeEventStore, runner: sdkJobRunner) }
        }
        Task {
            await agentRuntimeSupervisor.bootstrap()
            await MainActor.run { runtimeStatus.start() }
            await agentRuntimeRecovery.recoverAll()
            await MainActor.run {
                _ = sdkJobRunner?.markReady()
                // SDK Managers start only now (crow#1634): a start before the
                // reattach could miss a runner the previous crowd left, and
                // with the flag off the reconciler below moves them instead.
                sessionService?.markSDKRuntimeReady()
            }
            // An SDK review whose kickoff the last crowd cut short (its runner
            // never got the first message) gets it now, under the same
            // command id, or falls back to a terminal review (crow#1635).
            // Awaited, so the flag-off reconciler below never sees one
            // mid-kickoff.
            await sessionService?.resumeCutSDKReviewKickoffs()
            // With the runners reattached (and recovery starting none while
            // the flag is off) their turns are known: while the SDK runtime
            // flag is off, move SDK sessions back to the terminal at their next
            // idle moment, now and on every config reload (crow#1624).
            await sessionService?.reconcileSDKRuntimeFlag()
            // Turning off OpenCode's running without asking reaches the
            // sessions that run now (crow#2039).
            await agentRuntimeSupervisor.reconcileWithoutAsking()
            sdkFlagReconciler.arm {
                Task { await sessionService?.reconcileSDKRuntimeFlag() }
                Task { await agentRuntimeSupervisor.reconcileWithoutAsking() }
            }
        }
        // One input route per session (crow#1623). SDK sessions' open
        // requests come from the event store's projection. Auto-respond
        // reaches SDK sessions through the supervisor, and a loop releases the
        // prompts it held for them once their holds clear. Installed before the
        // board poll starts, so its first transitions already take this route.
        let agentRequests: any AgentRuntimeRequestSource = AgentEventStoreRequestSource(store: agentEventStore.store)
        await MainActor.run {
            // The SDK sessions' message queue (crow#1631): the RPCs and the
            // supervisor's turn-ended callback reach it through SessionService.
            // Its router counts what it sends in the session's attention
            // record (crow#1812), as the queuing sender's. An operator's
            // queued message wakes a snoozed session when they queue it, not
            // when it goes, so one queued before the snooze doesn't end it
            // (crow#1828).
            sessionService?.agentQueue = AgentMessageQueue(
                appState: appState, store: store,
                router: AgentInputRouter(
                    appState: appState, runtime: agentRuntimeSupervisor, requests: agentRequests,
                    attention: sessionService?.attention, snooze: sessionService?.snooze))
            guard let autoRespond else { return }
            autoRespond.delivery = .init(router: AgentInputRouter(
                appState: appState, runtime: agentRuntimeSupervisor, requests: agentRequests,
                attention: sessionService?.attention))
            autoRespond.startRuntimeReleaseLoop()
        }

        // Child notices (crow#1831): a child's run ending or request opening
        // (from the committed batches) and its PR merging or closing (from the
        // board poll's completion) become one coalesced message to its parent,
        // sent through the same input route once the parent can take it. The
        // per-child cap is read from config.json at each use, and only while
        // news waits.
        let childNoticeDevRoot = options.devRoot
        let childNotices = await MainActor.run { () -> ChildNoticeController in
            let config: @MainActor () -> AppConfig? = {
                ConfigStore.loadConfig(devRoot: ConfigStore.loadDevRoot() ?? childNoticeDevRoot)
            }
            let controller = ChildNoticeController(
                appState: appState,
                router: AgentInputRouter(
                    appState: appState, runtime: agentRuntimeSupervisor, requests: agentRequests,
                    attention: sessionService?.attention),
                intervalMinutes: { config()?.defaults.childNoticeMinutes ?? ConfigDefaults.defaultChildNoticeMinutes })
            tracker.onSessionPRFinished = { [weak controller] id, merged, number in
                controller?.notePRFinished(childID: id, merged: merged, prNumber: number)
            }
            controller.start()
            return controller
        }
        Task.detached { await ChildNoticeController.follow(runtimeEventStore, controller: childNotices) }

        // Noticing an AWS sign-in (crow#2014): asks the AWS CLI about the
        // profiles the operator added while a session waits on one, and sends
        // that session one message once it is signed in, under the same holds
        // as a child notice. It never reads a credential.
        let awsSignIn = await MainActor.run { () -> AWSSignInService in
            let service = AWSSignInService(
                appState: appState,
                router: AgentInputRouter(
                    appState: appState, runtime: agentRuntimeSupervisor, requests: agentRequests,
                    attention: sessionService?.attention),
                readiness: { childNotices.readiness(parentID: $0) },
                host: .live(),
                changed: { await eventHub.broadcast() })
            service.start()
            return service
        }

        // Write-actions that mutate session state run locally on the daemon's
        // own SessionService / store — the sole authority (ADR 0007).

        // Push a `changed` nudge whenever the tracker's in-flight state moves,
        // so clients can render a refresh indicator for the *automatic* poll.
        // `isLoadingIssues` is runtime-only (not store-backed), so nothing else
        // announces it. Wired unconditionally — it needs no cockpit, unlike the
        // automations below (CROW-771).
        await MainActor.run {
            tracker.onLoadingIssuesChanged = { Task { await eventHub.broadcast() } }
            // A PR Crow saw merge keeps its sessions' attention records
            // (crow#1812), so the Scorecard can roll them up after the
            // sessions are gone.
            tracker.onPRAttributionsChanged = { [weak appState] in
                guard let appState else { return }
                sessionService?.attention.snapshotMerged(Array(appState.prAttributions.values))
            }
            // A direct Merge PR marks its PR merged in `prStatus` outside the
            // poll, which is runtime-only too: push it the way a poll does, so
            // other tabs, the desktop window and phones drop Merge PR now
            // (CROW-1602).
            autoRespond?.onPRStatusChanged = { Task { await eventHub.broadcast() } }
        }

        // Codex usage limits (CROW-1541): show the limit on the card instead of
        // Done, and hold auto-respond prompts until it resets. Reads each Codex
        // session's rollout (its pane as a fallback). Started BEFORE the board
        // poll, and `start` reads once before its first sleep: the poll's first
        // refresh re-emits transitions for PRs already failing (empty
        // `previousPRStatus` after a restart), and auto-respond holds them only
        // if the limit is already known. Nothing here keeps the monitor: its
        // loop holds it for the life of the daemon, like the other polls.
        if sessionService != nil {
            await MainActor.run {
                UsageLimitMonitor(appState: appState, autoRespond: autoRespond).start()
            }
        }

        // Session snoozes (crow#1828): a push, so open browsers move a row the
        // moment it is snoozed or wakes; and the 30 s check, so a snooze ends on
        // time, or on a wake event, and a session idle for a week moves to Later
        // (crow#1987), with every browser closed.
        if let sessionService {
            await MainActor.run {
                let snooze = sessionService.snooze
                snooze.config = { ConfigStore.loadConfig(devRoot: options.devRoot) }
                snooze.paneCommands = { TerminalRouter.paneCurrentCommands() }
                snooze.onChange = { Task { await eventHub.broadcast() } }
                snooze.unsettledNeeds = { [weak tracker] in tracker?.unsettledNeeds(for: $0) ?? [:] }
                snooze.start()
            }
        }

        // Drive the board poll. It also performs the terminal "takeover" (adopt
        // persisted tmux windows + ensure the Manager) on startup (CROW-581).
        startBoardPoll(
            tracker: tracker, eventHub: eventHub, sessionService: sessionService,
            appState: appState, devRoot: options.devRoot)

        // Drive the session-log collector (CROW-1056). Opt-in and default OFF —
        // the tick is a cheap no-op until a workspace ticks `uploadSessionLogs`
        // and has a gateway to reuse. Terminal-independent (it reads harness log
        // files off disk), so it runs whenever `crowd` runs.
        //
        // First carry any legacy global `logSync` opt-in over to the per-workspace
        // checkbox (CROW-1070), once, under the config lock before the poll starts.
        ConfigStore.migrateLogSyncAtBoot(devRoot: options.devRoot)
        startLogSyncPoll(appState: appState, collector: logSyncCollector)

        // The machine heartbeat (crow#1821). Idle until `machines.identity` is
        // on; then it registers this machine with each Corveil destination log
        // sync uploads to, every 30 s.
        // This machine's cores, CPU and memory (crow#1832): sent with the
        // heartbeat while `machines.picker` is on, and read by the picker when
        // it scores this machine. Primed now, so the first sample has a span
        // to average CPU over.
        let hostSampler = HostResourceSampler.live()
        hostSampler.prime()
        // Finds the operator's other Crows on Tailscale, and this machine's own
        // address there, which the heartbeat sends (ADR 0055). Idle until
        // `machines.tailnet` is on.
        let tailnetPeers = TailnetPeerService(devRoot: options.devRoot, httpPort: options.httpPort)
        _ = tailnetPeers.start()
        let machineHeartbeat = MachineHeartbeatService(
            devRoot: options.devRoot, resources: { hostSampler.sample() },
            webURL: { await tailnetPeers.webURL() })
        _ = machineHeartbeat.start()

        // The live-state push (crow#1825). Idle until `machines.fleet` and
        // `machines.identity` are on; it starts once the command router it
        // reads through exists, below.
        let fleetPush = FleetPushService(devRoot: options.devRoot)
        // Dispatch (crow#1824). Idle until `machines.dispatch` and
        // `machines.identity` are on and `crow machine dispatch enable` opted
        // this machine in; then it takes the sessions Corveil queued for it,
        // starting each through the router's guarded spawn RPCs.
        let dispatchRouter = DispatchRouterBox()
        // Deterministic dispatch's log (crow#1805), read by dispatch to fail a
        // run whose `start-work` failed with nothing to finish it, and written
        // by the dispatcher below.
        let dispatchLog = DispatchLog.live
        let machineDispatch = MachineDispatchService(
            devRoot: options.devRoot,
            effects: .live(appState: appState, store: store, router: dispatchRouter, devRoot: options.devRoot,
                           dispatchLog: dispatchLog))

        // Gateway-traffic verification for the debug-mode recording indicator
        // (CROW-1423). Reads no Corveil request log unless debug mode is on.
        startGatewayTrafficPoll(appState: appState, devRoot: options.devRoot)

        // Wire the IssueTracker's config-flag providers and its notification-only
        // outcome hooks. Terminal-INDEPENDENT, so this runs whenever `crowd` runs —
        // merging a Ship PR is a pure gh/GraphQL call and
        // auto-rebase is pure git; neither needs tmux, and a broadcast needs only
        // the event hub. Bundling these behind the cockpit is what silently killed
        // every automation on a daemon started without tmux (CROW-782): the
        // providers stayed at their `{ false }` defaults and `applyAutoMerge`
        // bailed on its first guard, every poll, with no log line. The retired
        // AppDelegate wired them unconditionally; this restores that.
        //
        // The merge train first (crow#1983): where it acts, these leave merges,
        // branch updates and `ci:full` to it.
        let mergeTrain = await MainActor.run {
            startMergeTrain(
                appState: appState, tracker: tracker, autoRespond: autoRespond, storeURL: store.storeURL,
                devRoot: options.devRoot)
        }
        await MainActor.run {
            wireTrackerAutomations(
                tracker: tracker, appState: appState, devRoot: options.devRoot,
                autoRespond: autoRespond, eventHub: eventHub)
        }

        // Wire the automations that DO need a terminal / SessionService to act:
        // crow:auto workspace spawns, auto-respond + conflict hand-off dispatch,
        // session completion/in-review, auto-cleanup teardown, review auto-kickoff
        // (CROW-581). Without a cockpit these stay nil and the corresponding paths
        // are inert no-ops — but auto-merge above keeps working.
        // One chain for auto-review and the start-review RPC. Two instances
        // let a manual start race an auto kickoff (CROW-406) and leave the
        // RPC working while the auto queue is wedged (CROW-1323).
        let reviewSerializer = ReviewKickoffSerializer()
        // Deterministic dispatch (crow#1804): one dispatcher for the label
        // watchers and the board / Scratch / MCP RPCs, so its concurrency cap
        // covers every entry point. Each finished dispatch lands in the
        // dispatch log (crow#1805), made above.
        let dispatcher = makeLiveDispatcher(
            appState: appState, devRoot: options.devRoot, eventHub: eventHub, sessionService: sessionService,
            log: dispatchLog, sdkHost: { await agentRuntimeStatus.status() })
        if let sessionService {
            await MainActor.run {
                wireTerminalAutomations(
                    tracker: tracker, appState: appState, sessionService: sessionService,
                    autoRespond: autoRespond, devRoot: options.devRoot,
                    reviewSerializer: reviewSerializer, eventHub: eventHub, dispatcher: dispatcher)
            }
        }

        // The CI queue controller (crow#1787, experimental). Off until
        // `ciQueue.enabled`; terminal-independent, so it runs on any crowd.
        let ciQueue = await MainActor.run {
            startCIQueueController(
                appState: appState, tracker: tracker, devRoot: options.devRoot, autoRespond: autoRespond,
                eventHub: eventHub, train: mergeTrain)
        }

        // What each merge costs (crow#1982): reads GitHub every quarter of an
        // hour, and never writes to it.
        let mergeNumbers = await MainActor.run {
            startMergeNumbers(
                appState: appState, tracker: tracker, storeURL: store.storeURL, devRoot: options.devRoot,
                eventHub: eventHub)
        }

        // Release records, and following each planned release from its tag to
        // what is live (crow#2016). Asks GitHub only while one is under way.
        // It writes to GitHub only what the operator approved on the release's
        // card, with the trial `release.approvals` on: the tag (crow#2018), and
        // running its failed jobs again or cancelling its run (crow#2019).
        let releaseMessages = ReleaseMessengerBox()
        let releases = ReleaseRPC.live(devRoot: options.devRoot, changed: {
            // Open pages draw a release's card again (crow#2017).
            Task { await eventHub.broadcast() }
            Task { @MainActor in releaseMessages.messenger?.kick() }
        })
        await MainActor.run {
            releaseMessages.messenger = ReleaseMessenger(
                releases: releases,
                router: AgentInputRouter(
                    appState: appState, runtime: agentRuntimeSupervisor, requests: agentRequests,
                    attention: sessionService?.attention),
                readiness: { childNotices.readiness(parentID: $0) })
            releaseMessages.messenger?.kick()
        }
        await releases.watcher?.start()
        await releases.tagger?.start()
        await releases.runner?.start()
        // The checks of a release that wait for a date (crow#2021): one Manager
        // for all that are due, with the same trial on.
        let releaseSchedule = releases.schedule(ReleaseScheduleHost(
            devRoot: options.devRoot, appState: appState, sessionService: sessionService,
            waitsForAWS: { id in awsSignIn.waits.contains { $0.sessionID == id } },
            clone: { await releases.clone(of: $0) }).io)
        await releaseSchedule.start()
        startOldReleaseJobsPoll(devRoot: options.devRoot, releases: releases)
        // For the snooze check, with every browser closed: `list-sessions`
        // reads them too (crow#1987). A wait can start with time alone.
        Task {
            while !Task.isCancelled {
                let waits = ReleaseRPC.waits(in: releases.sessionsJSON())
                await MainActor.run { appState.releaseWaits = waits }
                try? await Task.sleep(for: .seconds(SessionSnooze.checkInterval))
            }
        }

        // One durable startup line so "were automations even armed?" is
        // answerable from the log alone, without a rebuild (CROW-782).
        let cfg = ConfigStore.loadConfig(devRoot: options.devRoot)
        CrowLog.automation(
            "startup: tmux=\(cockpit == nil ? "missing" : "present") "
            + "terminalAutomations=\(sessionService == nil ? "off" : "on") "
            + "autoMergeWatcherEnabled=\(cfg?.autoMergeWatcherEnabled ?? false) "
            + "autoCreateWatcherEnabled=\(cfg?.autoCreateWatcherEnabled ?? false) "
            + "respondToChangesRequested=\(cfg?.autoRespond.respondToChangesRequested ?? false) "
            + "autoRebaseAndResolveConflicts=\(cfg?.autoRespond.autoRebaseAndResolveConflicts ?? false) "
            + "prUpdateStrategy=\((cfg?.autoRespond.prUpdateStrategy ?? .default).rawValue)"
            + "\(Self.workspacePRUpdateStrategyOverrides(cfg)) "
            + "modernizeAfterDays=\(cfg?.autoRespond.modernizeAfterDays ?? AutoRespondSettings.defaultModernizeAfterDays) "
            + "autoCompact=\(cfg?.contextCompaction.autoCompact ?? false) "
            + "ciQueue=\(cfg?.ciQueue.enabled ?? false) "
            + "mergeTrainActs=\(cfg?.mergeTrain.actingRepos.joined(separator: ",") ?? "")")

        // Scheduled jobs (CROW-317) — run them headless too. `JobScheduler.start()`
        // uses a `RunLoop.main` Timer the daemon lacks, so build it here and drive
        // `tick()` from an explicit async loop, gated on authority (CROW-581).
        // Hoisted out of the `if let sessionService` block so it can also back the
        // `run-job` RPC's local path via `makeCommandRouter` below (ADR 0007).
        // Shared jobs (CROW-1607, ADR 0036). Built whether or not tmux is here,
        // so `crow job list` shows them on any daemon; only a scheduler fires
        // them. It does nothing until `config.sharedJobs` names a repo.
        let sharedJobs = await MainActor.run {
            SharedJobsService(
                devRoot: options.devRoot,
                settingsProvider: { ConfigStore.loadConfig(devRoot: options.devRoot)?.sharedJobs })
        }
        startSharedJobsRefreshPoll(service: sharedJobs)

        let jobScheduler: JobScheduler? = await MainActor.run { () -> JobScheduler? in
            guard let sessionService else { return nil }
            let scheduler = JobScheduler(appState: appState, sessionService: sessionService)
            scheduler.jobsProvider = { ConfigStore.loadConfig(devRoot: options.devRoot)?.jobs ?? [] }
            scheduler.sharedJobs = sharedJobs
            // Which runtime a run uses (crow#1633): the flag and
            // `sdkRuntime.byKind.job`, read at each run.
            scheduler.sdkRuntimeProvider = {
                ConfigStore.loadConfig(devRoot: options.devRoot)?.sdkRuntime ?? SDKRuntimeSettings()
            }
            scheduler.sdkJobs = sdkJobRunner
            // Claim a shared job's period only where it can run: its workspace
            // must be configured on this machine.
            scheduler.canRunProvider = { job in
                ConfigStore.loadConfig(devRoot: options.devRoot)?.workspaces
                    .contains { $0.name == job.workspace } ?? false
            }
            scheduler.devRootProvider = { options.devRoot }
            scheduler.onJobRun = { jobID, record, advancesSchedule in
                // Jobs (incl. `lastRunAt` and the run history, CROW-1606) live
                // in config.json, not the store — persist under the shared
                // config lock so a Settings save can't clobber it (review #10).
                ConfigStore.withConfigLock {
                    guard var config = ConfigStore.loadConfig(devRoot: options.devRoot),
                          let idx = config.jobs.firstIndex(where: { $0.id == jobID }),
                          config.jobs[idx].recordRun(record, advancesSchedule: advancesSchedule) else { return }
                    try? ConfigStore.saveConfig(config, devRoot: options.devRoot)
                }
            }
            // How an SDK run ended (crow#1980), and what a Manager job's run
            // learned about its Manager. Same lock.
            let changeJobs: @MainActor (_ body: (inout [JobConfig]) -> Bool) -> Void = { body in
                ConfigStore.withConfigLock {
                    guard var config = ConfigStore.loadConfig(devRoot: options.devRoot), body(&config.jobs) else { return }
                    try? ConfigStore.saveConfig(config, devRoot: options.devRoot)
                }
            }
            scheduler.onJobRunEnded = { jobID, startedAt, sessionID, end in
                changeJobs { jobs in
                    guard let idx = jobs.firstIndex(where: { $0.id == jobID }) else { return false }
                    return jobs[idx].runs.end(startedAt: startedAt, sessionID: sessionID, end)
                }
            }
            scheduler.onManagerWorkspace = { jobID, workspace in
                changeJobs { JobConfig.noteManagerWorkspace(workspace, job: jobID, in: &$0) }
            }
            scheduler.onManagerReplaced = { gone, new, workspace in
                changeJobs { JobConfig.replaceManager(gone, with: new, workspace: workspace, in: &$0) }
            }
            sharedJobs.runLog = scheduler.sharedRuns
            return scheduler
        }
        if let jobScheduler { startJobPoll(scheduler: jobScheduler) }

        // Pre-expiry compaction (CROW-1493): types `/compact` into large, idle
        // Claude Code sessions while their prompt cache is still warm. Needs a
        // pane to type into, so tmux-only like the jobs above; the setting is
        // re-read every tick and the whole pass is a no-op while it's off (the
        // default).
        if sessionService != nil {
            let autoCompact = await MainActor.run {
                AutoCompactController(
                    appState: appState,
                    settingsProvider: {
                        ConfigStore.loadConfig(devRoot: options.devRoot)?.contextCompaction
                            ?? ContextCompactionSettings()
                    })
            }
            startAutoCompactPoll(controller: autoCompact)
        }

        // Upstream version check (CROW-938): compare the stamped build SHA against
        // corveil/crow main. Runs on a long interval and caches the result in
        // memory — failures are silent and never block startup. `buildInfo` is
        // loaded at the top of `run` (CROW-1458).
        let versionUpdateService = await MainActor.run {
            VersionUpdateService(buildInfo: buildInfo)
        }
        startVersionUpdatePoll(
            service: versionUpdateService, devRoot: options.devRoot, eventHub: eventHub)

        // Every machine's build, and updating this one (ADR 0056).
        let machineBuilds = MachineBuildsService.live(
            build: buildInfo, devRoot: options.devRoot, peers: tailnetPeers, versions: versionUpdateService)
        _ = machineBuilds.start(changed: { await eventHub.broadcast() })
        let updates = UpdateService(host: .live(
            options: options, arguments: arguments, build: buildInfo, launched: launchedBinary,
            changed: { await eventHub.broadcast() }))

        let corveilManagedRoot = JSONStore.defaultDirectory
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("corveil", isDirectory: true)
        let corveilAutoUpdateService = CorveilAutoUpdateService(
            devRoot: options.devRoot,
            managedRoot: corveilManagedRoot,
            userAgent: "Crow/\(buildInfo.version)",
            onSkillWarning: { warning in
                await MainActor.run { appState.corveilSkillInstallWarning = warning }
            })
        startCorveilAutoUpdatePoll(
            service: corveilAutoUpdateService, devRoot: options.devRoot, eventHub: eventHub)

        // Delegate any method the daemon's curated router doesn't explicitly own
        // to the app's FULL engine router (hook-event, send, link/ticket ops,
        // resync-jira, get-session, list-worktrees, …). This makes a "missing
        // handler" structurally impossible: crowd answers everything the app does,
        // not a hand-copied subset (ADR 0007; CROW-581). Needs a live
        // SessionService — its EngineContext is non-optional; with no tmux there's
        // nothing to fall back to (spawn/terminal RPCs were already disabled).
        let engineDevRoot = options.devRoot
        let engineFallback: CommandRouter? = await MainActor.run { () -> CommandRouter? in
            guard let sessionService else { return nil }
            let ctx = EngineContext(
                appState: appState, store: store, sessionService: sessionService,
                issueTracker: tracker, telemetryPort: telemetryPort, devRoot: engineDevRoot,
                hostBridge: NoopHostBridge(),
                loadConfig: {
                    let dr = ConfigStore.loadDevRoot() ?? engineDevRoot
                    guard let cfg = ConfigStore.loadConfig(devRoot: dr) else { return nil }
                    return (dr, cfg)
                },
                applyConfig: { incoming in
                    try? ConfigStore.saveConfig(incoming, devRoot: engineDevRoot)
                    return ConfigStore.loadConfig(devRoot: engineDevRoot)
                },
                agentRuntime: agentRuntimeSupervisor,
                agentRequests: agentRequests)
            return makeEngineRouter(ctx)
        }

        let soundLibrary = CustomSoundLibrary.live
        let skinSources = WebSkinSources(
            webDir: options.webDir, store: .live, devRoot: options.devRoot)
        // The runtime host check's first run. Never awaited: `claude --version`
        // can take up to 20 s, and nothing at startup depends on the answer.
        agentRuntimeStatus.refreshInBackground()

        // Push to phones and browsers with Crow closed (ADR 0053). Idle until a
        // device turns it on.
        let pushDevRoot = options.devRoot
        let webPush = WebPushService(
            settings: { ConfigStore.loadConfig(devRoot: pushDevRoot)?.notifications },
            snapshot: { await MainActor.run { WebPushService.sessionStates(appState) } })
        await eventHub.observeNotifications { event, key, title, body in
            Task { await webPush.notify(event, key: key, title: title, body: body) }
        }
        _ = await eventHub.subscribe { frame in
            guard frame == EventHub.changedFrame else { return }
            Task { await webPush.noteChange() }
        }
        await MainActor.run {
            tracker.onNewReviewRequests = { requests in
                Task {
                    for request in requests {
                        await webPush.notify(
                            .reviewRequested, key: request.id,
                            title: "Review requested — \(request.repo)#\(request.prNumber)", body: request.title)
                    }
                }
            }
        }

        // A finished session's reply, and what a session begins to wait on the
        // operator for, posted to a webhook (ADR 0054).
        let webhooks = WebhookService(
            isOn: { ConfigStore.loadConfig(devRoot: pushDevRoot).map { ExperimentFlags.isOn(.sessionWebhooks, in: $0) } ?? false },
            describe: { await WebhookService.describe($0, appState: appState, devRoot: pushDevRoot) },
            sdkReply: { id in
                guard await MainActor.run(body: { appState.sessions.first { $0.id == id }?.agentRuntime == .sdk }),
                      let snapshot = try? await agentEventStore.store.snapshot(session: id, itemLimit: 50) else { return nil }
                return WebhookService.reply(in: snapshot)
            },
            needs: {
                let config = ConfigStore.loadConfig(devRoot: pushDevRoot)
                return await MainActor.run { WebhookService.currentNeeds(appState, config: config) }
            })
        _ = await eventHub.subscribe { frame in
            guard frame == EventHub.changedFrame else { return }
            Task { await webhooks.noteChange() }
        }
        await MainActor.run {
            appState.onAgentDone = { id, response in
                Task { await webhooks.sessionDone(id, response: response) }
            }
        }

        let commandRouter = makeCommandRouter(
            appState: appState, store: store, git: git, devRoot: options.devRoot,
            cockpit: cockpit, tracker: tracker,
            sessionService: sessionService, autoRespond: autoRespond, jobScheduler: jobScheduler,
            sharedJobs: sharedJobs,
            rebuildScorecard: rebuildScorecard, versionUpdateService: versionUpdateService,
            corveilAutoUpdateService: corveilAutoUpdateService,
            soundLibrary: soundLibrary,
            skinSources: skinSources,
            tuiRecorder: tuiRecorder,
            agentRuntimeStatus: agentRuntimeStatus,
            claudeAuth: claudeAuth,
            awsSignIn: awsSignIn,
            agentRuntime: agentRuntimeSupervisor,
            agentEventStore: agentEventStore.store,
            reviewSerializer: reviewSerializer,
            httpHost: options.host,
            httpPort: options.httpPort,
            seenOrigin: .shared,
            ciQueue: ciQueue,
            mergeTrain: mergeTrain,
            mergeNumbers: mergeNumbers,
            webDiag: .live,
            dispatcher: dispatcher,
            dispatchLog: dispatchLog,
            machineHeartbeat: machineHeartbeat,
            fleetPush: fleetPush,
            machineDispatch: machineDispatch,
            hostSampler: hostSampler,
            tailnetPeers: tailnetPeers,
            machineBuilds: machineBuilds,
            updates: updates,
            releases: releases,
            webPush: webPush,
            webhooks: webhooks,
            fallback: engineFallback)
        dispatchRouter.router = commandRouter
        _ = machineDispatch.start()

        // The live-state push reads the RPCs MCP reads, in process, and
        // follows `EventHub`'s `changed` frames (crow#1825).
        await fleetPush.attach { method, params in
            let response = await commandRouter.handle(
                request: JSONRPCRequest(id: 0, method: method, params: params))
            if let error = response.error { throw FleetPushService.ReadError(message: error.message) }
            return response.result ?? [:]
        }
        _ = await eventHub.subscribe { frame in
            guard frame == EventHub.changedFrame else { return }
            Task { await fleetPush.noteChange() }
        }
        _ = fleetPush.start()

        // Unix socket — lets the existing `crow` CLI talk to the daemon. By
        // default this IS the app's well-known `crow.sock` (the daemon owns it in
        // the client-default world), so refuse to bind when another server already
        // answers on it (another crowd instance): `SocketServer.start()` unlinks
        // unconditionally, so binding would hijack that server's CLI channel. The
        // probe is live, so a *stale* socket file is reclaimed, not skipped
        // (CROW-581 review).
        if Self.socketInUse(options.socketPath) {
            log("WARNING: \(options.socketPath) is already in use (another crowd instance). "
                + "Not binding the Unix socket to avoid hijacking it — use a distinct --socket. Continuing with HTTP/WS only.")
        } else {
            let socketServer = SocketServer(socketPath: options.socketPath, router: commandRouter)
            do {
                try socketServer.start()
                log("JSON-RPC Unix socket listening at \(options.socketPath)")
            } catch {
                log("WARNING: socket bind failed (\(error)); continuing with HTTP/WS only")
            }
        }

        // Web-access auth (CROW-593): shared session store + login rate limiter,
        // used by the HTTP middleware and both WS-upgrade gates.
        let sessions = SessionStore()
        // Periodically drop expired login tokens so a long-running daemon doesn't
        // accrue abandoned sessions (review #2 — SessionStore.prune had no caller).
        Task { while !Task.isCancelled { try? await Task.sleep(for: .seconds(300)); sessions.prune() } }
        let loginLimiter = LoginRateLimiter()

        // WebSocket router: JSON-RPC at /rpc, terminal byte-stream at /terminal.
        let wsRouter = Router(context: CrowWSContext.self)
        RPCWebSocketHandler.mount(on: wsRouter, commandRouter: commandRouter, eventHub: eventHub, agentEvents: agentEventHub, boundHost: options.host, sessions: sessions, devRoot: options.devRoot)
        DictationRoutes.mountLive(on: wsRouter, boundHost: options.host, sessions: sessions, devRoot: options.devRoot)
        if let cockpit { TerminalWebSocket.mount(on: wsRouter, cockpit: cockpit, boundHost: options.host, sessions: sessions, devRoot: options.devRoot, tuiRecorder: tuiRecorder) }

        // HTTP router: web UI, xterm assets, health.
        let httpRouter = Router(context: CrowHTTPContext.self)
        httpRouter.get("/health") { _, _ in "ok" }
        // Through the main actor, where a hang would stop everything else.
        httpRouter.get(RouterPath(HealthProbe.path)) { _, _ in await MainActor.run { "ok" } }
        // Web-access password gate + /login + /logout (CROW-593). Added before the
        // asset/board routes so the middleware wraps them.
        WebAuthRoutes.mount(on: httpRouter, sessions: sessions, loginLimiter: loginLimiter, devRoot: options.devRoot, webDir: options.webDir)
        // One-shot JSON-RPC for sandboxed `crow` CLIs that cannot reach crow.sock
        // (CROW-1220). Same router + gates as the /rpc WebSocket; POST only, so it
        // does not collide with the WS upgrade on GET.
        RPCHTTPHandler.mount(
            on: httpRouter, commandRouter: commandRouter, boundHost: options.host,
            devRoot: options.devRoot)
        // Local-only secret management (web password + AI gateways) as
        // Origin-checked HTTP POSTs, gated to a local-direct peer (CROW-593).
        SecretRoutes.mount(on: httpRouter, boundHost: options.host, devRoot: options.devRoot)
        // "Start Crow at login" for Settings → General — same local-only gating,
        // since it registers a launch agent on the host machine (CROW-769).
        AutostartRoutes.mount(on: httpRouter, boundHost: options.host, options: options)
        // Settings → Corveil CLI's Verify / Reinstall skill buttons (CROW-1011).
        // Local-only for the same reason as the two above: both run an absolute
        // path on this machine.
        CorveilRoutes.mount(
            on: httpRouter, boundHost: options.host, devRoot: options.devRoot, appState: appState)
        // Corveil Connect (OAuth) flow (CROW-1119): the loopback callback +
        // Connect trigger. Local-only, same rationale as the routes above — the
        // callback stores user-scoped OAuth tokens on the host. The in-flight
        // authorization store lives for the daemon's lifetime; a periodic prune
        // drops abandoned flows.
        let corveilPendingAuth = CorveilPendingAuthStore()
        Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                corveilPendingAuth.prune()
            }
        }
        CorveilIntegrationRoutes.mount(
            on: httpRouter, boundHost: options.host, devRoot: options.devRoot,
            httpPort: options.httpPort, pending: corveilPendingAuth)
        // Corveil token health (CROW-1125): renew the stored access token before it
        // expires, and latch a "Reconnect" state (surfaced by `crow corveil status`
        // and the Integrations tab) when a refresh is definitively rejected. Each
        // tick reloads the connection, so it needs no reactive config wiring; a
        // no-op tick when nothing is connected costs one disk read. Ticks first,
        // then sleeps, so an already-expired token is caught at boot rather than one
        // interval later.
        let corveilRefreshDevRoot = options.devRoot
        Task {
            while !Task.isCancelled {
                let outcome = await CorveilTokenRefreshWatcher.tick(devRoot: corveilRefreshDevRoot)
                switch outcome {
                case .refreshed:
                    log("Corveil access token refreshed")
                case .failed(let needsReconnect):
                    log("Corveil token refresh failed"
                        + (needsReconnect ? " — connection revoked, reconnect required" : " (will retry)"))
                case .noConnection, .notRefreshable, .notDue, .superseded:
                    break  // routine; no log
                }
                try? await Task.sleep(for: .seconds(CorveilTokenRefreshWatcher.tickInterval))
            }
        }
        // Read-only MCP for off-box clients (CROW-1004). Authenticates with a scoped
        // bearer token minted by `crow mcp token mint`, NOT the web-session cookie —
        // `/mcp` is listed in `WebAuthMiddleware.isAuthExempt` for that reason, and
        // `MCPRoutes` is strictly stricter than the middleware it replaces.
        MCPRoutes.mount(
            on: httpRouter,
            commandRouter: commandRouter,
            boundHost: options.host,
            devRoot: options.devRoot,
            serverVersion: buildInfo.version,
            seenOrigin: .shared)
        // OAuth for `/mcp` (CROW-1465), so Claude's connectors (web, Desktop,
        // mobile) can connect. Exempt from `WebAuthMiddleware` like `/mcp`; the
        // consent step always requires the web password. Registrations, consents
        // and codes are in memory only, pruned here.
        let mcpOAuthState = MCPOAuthState()
        Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                mcpOAuthState.prune()
            }
        }
        MCPOAuthRoutes.mount(
            on: httpRouter,
            boundHost: options.host,
            devRoot: options.devRoot,
            state: mcpOAuthState,
            // Its own budget, not `/login`'s: the consent page is public behind a
            // Funnel, and a stranger hammering it must not lock the operator out
            // of the web UI.
            consentLimiter: LoginRateLimiter(),
            registrationLimiter: LoginRateLimiter(max: 20, window: 60))
        // Who this machine is, for the operator's other Crows (ADR 0055).
        MachineDescriptorRoute.mount(on: httpRouter, devRoot: options.devRoot)
        let brandDevRoot = options.devRoot
        StaticAssets.mount(
            on: httpRouter, webDir: options.webDir, skins: skinSources,
            brandmark: { ConfigStore.loadConfig(devRoot: brandDevRoot)?.sidebar.brandmarkColor ?? .default })
        // Per-session generated images (diagrams/screenshots an agent dropped
        // in the scratch dir), served read-only + sandboxed (CROW-593).
        Artifacts.mount(on: httpRouter, boundHost: options.host)
        DictationRoutes.mount(on: httpRouter, boundHost: options.host)
        TuiRecordingRoutes.mount(on: httpRouter, boundHost: options.host, recorder: tuiRecorder)
        CustomSoundRoutes.mount(
            on: httpRouter, boundHost: options.host, library: soundLibrary)
        if let webDir = options.webDir {
            log("serving web UI live from \(webDir) (edit + refresh, no rebuild)")
        }

        let app = Application(
            router: httpRouter,
            server: .http1WebSocketUpgrade(
                webSocketRouter: wsRouter,
                // `HTTP1WebSocketUpgradeChannel.Configuration`, not a bare
                // `WebSocketServerConfiguration` — the latter binds to a
                // deprecated overload. Leaving `http1:` at its defaults
                // reproduces exactly what the no-configuration form built.
                configuration: .init(ws: webSocketConfiguration)),
            configuration: .init(
                address: .hostname(options.host, port: options.httpPort),
                serverName: "crowd"))

        log("HTTP/WS listening on http://\(options.host):\(options.httpPort) (terminal at /)")
        try await app.runService()
        // Runners keep going; the next crowd reattaches (crow#1618). Detach
        // first, so no runner event is being handled while the store closes.
        await agentRuntimeSupervisor.detachAll()
        // Close the event store's SQLite handle before we exit or re-exec, like
        // telemetry.db below: the re-exec'd image opens the same file.
        await agentEventStore.stop()
        // A sign-in still running stops with crowd (its whole process group).
        await claudeAuth.shutdown()
        await awsSignIn.shutdown()
        await releaseSchedule.stop()
        await releases.tagger?.stop()
        await releases.runner?.stop()
        await releases.watcher?.stop()
        #if canImport(Network)
        // Close the OTLP listener and the SQLite handle before we exit or re-exec —
        // the re-exec'd image binds the same port and opens the same db file (#772).
        if let telemetry { await telemetry.stop() }
        #endif
        // First-run setup (`run-setup`) asks us to re-exec so the freshly-written
        // devroot pointer is adopted by every subsystem that captured it at
        // startup (CROW-605). Hummingbird's runService() returns cleanly on
        // SIGTERM (NIO closes the TCP listener → port freed); we then drop the
        // flock and execv the same binary/args.
        if let record = Self.pendingUpdate { Self.handOver(record, arguments) }
        if Self.pendingReexec {
            Self.reexec(arguments)
        }
    }

    /// Set by `run-setup` so `run()` re-execs after graceful shutdown. Written
    /// from the RPC handler's Task and read once on the main run path after
    /// `runService()` returns — never mutated concurrently with a read.
    nonisolated(unsafe) static var pendingReexec = false

    /// Ask the daemon to shut down and re-exec itself (so a newly-written
    /// `~/Library/Application Support/crow/devroot` pointer is adopted). Delays
    /// the SIGTERM briefly so the JSON-RPC `ok` result can flush to the client
    /// before graceful shutdown begins (CROW-605).
    static func requestReexec() {
        pendingReexec = true
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            kill(getpid(), SIGTERM)
        }
    }

    /// Close the single-instance lock fd (no `O_CLOEXEC`, so an inherited fd
    /// would still hold the flock and the re-exec'd image's
    /// `acquireSingleInstanceLock` would fail), then re-exec the same binary
    /// and args. Does not return on success.
    ///
    /// Resolves the real executable path first — `execv(argv[0])` does **not**
    /// search `PATH`, so a user who ran `crowd` from `~/.local/bin` (the README
    /// install flow) would hit ENOENT and the daemon would `exit(1)` after the
    /// first-run wizard instead of restarting (review Yellow #2 / CROW-605).
    static func reexec(_ argv: [String]) {
        releaseLocks()
        // The new image still has its supervisor (ADR 0056).
        if updateLaunch.isSupervised { setenv(UpdateSupervisor.supervisedVariable, "\(getppid())", 1) }
        guard let argv0 = argv.first, !argv0.isEmpty else {
            logAndExit("re-exec failed: empty argv")
        }
        let cArgv: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        defer { for p in cArgv where p != nil { free(p) } }

        // `execv` replaces this image, taking the log drain thread with it, so
        // anything still queued would never be written (CROW-874). The os_log
        // copy survives regardless; this is for stderr / crowd.log.
        CrowLog.flush(timeout: 1.0)

        // Prefer the kernel's view of this process's executable (absolute path),
        // then a path-shaped argv[0], then `execvp` so a bare `crowd` on PATH still
        // restarts.
        if let resolved = resolvedExecutablePath() {
            execv(resolved, cArgv)
            log("re-exec failed (execv \(resolved)): \(String(cString: strerror(errno)))")
        } else if argv0.contains("/") {
            execv(argv0, cArgv)
            log("re-exec failed (execv \(argv0)): \(String(cString: strerror(errno)))")
        } else {
            execvp(argv0, cArgv)
            log("re-exec failed (execvp \(argv0)): \(String(cString: strerror(errno)))")
        }
        CrowLog.flush(timeout: 1.0)
        exit(1)
    }

    static func releaseLocks() {
        if singleInstanceLockFD >= 0 {
            close(singleInstanceLockFD)
            singleInstanceLockFD = -1
        }
        // Same rationale for the store lock (#759): an inherited fd keeps the
        // flock held, so the re-exec'd image's fail-closed store guard would
        // refuse to start.
        if storeWriterLockFD >= 0 {
            close(storeWriterLockFD)
            storeWriterLockFD = -1
        }
    }

    /// Decode a null-terminated `[CChar]` C-string buffer into a `String`,
    /// truncating at the first NUL. Replaces the deprecated `String(cString:)`
    /// array initializer.
    private static func decodeCString(_ buf: [CChar]) -> String {
        String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Absolute path of the running `crowd` binary, or `nil` if it can't be
    /// resolved (caller falls back to `execvp`). Exposed for tests.
    static func resolvedExecutablePath() -> String? {
        #if canImport(Darwin)
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buf, &size) == 0 else { return nil }
        // `_NSGetExecutablePath` may return a relative path; realpath makes it
        // absolute so a later cwd change can't break the re-exec.
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(buf, &resolved) != nil else { return decodeCString(buf) }
        return decodeCString(resolved)
        #elseif os(Linux)
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let n = readlink("/proc/self/exe", &buf, buf.count - 1)
        guard n > 0 else { return nil }
        buf[n] = 0
        return decodeCString(buf)
        #else
        return nil
        #endif
    }

    // Internal (not private): `LaunchScaffold` logs through the same prefix.
    //
    // Routed through `CrowLog` so it cannot block: this used to be a synchronous
    // `FileHandle.standardError.write`, which stalls the caller when stderr is a
    // tty nobody is draining — and `CrowDaemon` is `@MainActor` (CROW-874). The
    // `[crowd]` prefix stays inside the message so these lines read as they
    // always have, now with a leading timestamp.
    static func log(_ message: String) {
        CrowLog.info("[crowd] \(message)")
    }

    /// Log a final line, drain the sink, then exit. `CrowLog` delivery is
    /// asynchronous (CROW-874), so a bare `exit()` right after `log()` would
    /// race the drain and lose the message explaining why the daemon stopped.
    /// The flush is bounded — a wedged stderr delays shutdown by at most a
    /// second, and the os_log copy was already made on this thread regardless.
    private static func logAndExit(_ message: String, code: Int32 = 1) -> Never {
        log(message)
        CrowLog.flush(timeout: 1.0)
        exit(code)
    }
}

extension CrowDaemon {
    /// The startup warning for a `--host` other hosts could reach, or nil for a
    /// loopback bind.
    static func webAccessBindWarning(host: String) -> String? {
        guard !WebSocketOriginGuard.isLoopbackHost(host) else { return nil }
        return "WARNING: binding to non-loopback host \(host) — the web UI, /rpc and /terminal refuse requests "
            + "that come directly from other hosts, with or without a web password. For remote access, set a web "
            + "password and put an HTTPS proxy (such as tailscale serve) in front of crowd on loopback."
    }

    /// The startup line on remote web access: off with no web password, or on with
    /// one. Either way it warns that a loopback forwarder which omits
    /// X-Forwarded-For (ssh -L / socat / cloud port-forward) presents as a trusted
    /// local peer and gets in (review #1; `WebAuthGuard.authorize`).
    static func webAccessStartupLine(config: AppConfig?) -> String {
        let forwarder = "a loopback forwarder that omits X-Forwarded-For (ssh -L, socat, cloud port-forward) "
            + "is trusted as local and bypasses"
        guard WebAuthGuard.hasPassword(config) else {
            return "remote web access is off: no web password is set (to turn it on, run `crow web-password set` "
                + "and put an HTTPS proxy in front of crowd on this machine). "
                + "Note: \(forwarder) this."
        }
        return "WARNING: a web password is set, but \(forwarder) it — make sure your proxy sets X-Forwarded-For."
    }

    /// `" (workspace overrides: A=merge, B=rebase)"` for the startup line, or
    /// `""` when no workspace overrides the global PR update strategy
    /// (CROW-1544). Sorted so the line is stable between restarts.
    static func workspacePRUpdateStrategyOverrides(_ config: AppConfig?) -> String {
        let overrides = (config?.workspaces ?? [])
            .compactMap { ws in ws.prUpdateStrategy.map { "\(ws.name)=\($0.rawValue)" } }
            .sorted()
        return overrides.isEmpty ? "" : " (workspace overrides: \(overrides.joined(separator: ", ")))"
    }
}
