import CrowCore
import CrowEngine
import CrowGit
import CrowIPC
import CrowPersistence
import CrowTerminal
import Foundation

/// Builds the daemon's `CommandRouter`. Handlers mirror the corresponding
/// closures in the macOS app's `AppDelegate.startSocketServer`, but operate
/// purely on `AppState` + `JSONStore` (+ `GitManager` / the tmux `cockpit`)
/// with no AppKit or `SessionService` dependency, so the same domain logic
/// runs on a headless Linux `crowd` (CROW-581).
///
/// This function is a thin assembler (CROW-1134): it constructs shared deps
/// (`ReviewKickoffSerializer`, the Corveil org-list cache, …), merges
/// per-concern handler maps, and returns `CommandRouter(handlers:fallback:)`.
/// Each verb group lives in its own `*RPCHandlers.swift` file so Swift's
/// type-checker solver budget isn't spent on one giant dictionary literal —
/// and so `scripts/check-cli-parity.sh` can glob every registration file.
///
/// Method set:
/// - M0: `new-session`, `list-sessions`, `add-worktree`.
/// - M2 (web UI): expanded `list-sessions`, plus `list-terminals`,
///   `new-terminal`, `close-terminal` (per-session tmux windows).
///
/// `appState` is `@MainActor`-isolated; each handler hops to the main actor for
/// the in-memory mutation exactly as the app does, keeping the persisted
/// `store` and the observable `appState` in lockstep. `cockpit` is nil when no
/// tmux binary was found — terminal handlers then return an application error.
func makeCommandRouter(
    appState: AppState,
    store: JSONStore,
    git: GitManager,
    devRoot: String,
    cockpit: TerminalCockpit?,
    tracker: IssueTracker? = nil,
    sessionService: SessionService? = nil,
    autoRespond: AutoRespondCoordinator? = nil,
    jobScheduler: JobScheduler? = nil,
    // Shared jobs (CROW-1607, ADR 0036). Nil in tests that don't exercise them;
    // the `job-*` verbs then see local jobs only.
    sharedJobs: SharedJobsService? = nil,
    // Backs `rebuild-scorecard` (#767). Defined by the daemon where both the
    // SessionService and the telemetry receiver are in scope; nil when telemetry
    // is off (there'd be no DB to rebuild from).
    rebuildScorecard: (@MainActor @Sendable () async -> Void)? = nil,
    versionUpdateService: VersionUpdateService? = nil,
    corveilAutoUpdateService: CorveilAutoUpdateService? = nil,
    // The Corveil org-list cache (CROW-1121), shared between the connection verbs
    // (so `corveil-disconnect` can invalidate it) and the provisioning verbs.
    // Injectable so a test can observe the invalidation; one per router otherwise.
    corveilOrgCache: CorveilOrgListCache = CorveilOrgListCache(),
    soundLibrary: CustomSoundLibrary = .live,
    // Built-in + custom web UI skins (CROW-1334). The default serves the
    // bundled built-ins only and no store, so a router built by a test can't
    // touch the user's Application Support; production passes `.live`.
    skinSources: WebSkinSources = WebSkinSources(),
    tuiRecorder: TuiRecorder? = nil,
    // The Agent SDK runtime host check behind `agent-runtime-status`
    // (crow#1615). Nil: the RPC answers with an application error.
    agentRuntimeStatus: AgentRuntimeStatusService? = nil,
    // Claude sign-in and account status (crow#1616). Nil: its RPCs answer
    // with an application error.
    claudeAuth: ClaudeAuthService? = nil,
    // Noticing an AWS sign-in (crow#2014): the `aws-*` RPCs, and `aws_waits`
    // on `list-sessions`. Nil: they answer with an application error.
    awsSignIn: AWSSignInService? = nil,
    // The SDK runtime supervisor (crow#1618): `agent_runner` on
    // `list-sessions` rows, and `start-agent` (crow#1622). Nil reports a
    // stopped runner for SDK sessions, and `start-agent` answers with an
    // application error.
    agentRuntime: (any AgentRuntimeControl)? = nil,
    // The SDK runtime's event store (crow#1620): `get-agent-events` and
    // `get-agent-snapshot`. Nil: they answer with an application error.
    agentEventStore: AgentEventStore? = nil,
    // The auto-review watcher and `start-review` must share this chain.
    // A second instance lets a manual start race an auto kickoff (CROW-406)
    // and hides a wedged auto queue behind a still-working RPC (CROW-1323).
    // The default exists so tests that don't exercise kickoff build a router
    // without threading one through; production passes the daemon's instance.
    reviewSerializer: ReviewKickoffSerializer = ReviewKickoffSerializer(),
    // Where `crowd` listens and the last origin seen through a trusted proxy,
    // for `mcp-connect-get` (CROW-1705). The defaults match `DaemonOptions`'
    // own and give a test router a fresh, empty recorder; production passes
    // the bound address and `MCPSeenOrigin.shared`.
    httpHost: String = "127.0.0.1",
    httpPort: Int = 8787,
    seenOrigin: MCPSeenOrigin = MCPSeenOrigin(),
    // The CI queue controller (crow#1787). Nil: `get-ci-queue` reports the
    // flag only and `ci-queue-control` answers with an application error.
    ciQueue: CIQueueController? = nil,
    // The merge train (crow#1978). Nil: `get-merge-train` and
    // `get-merge-train-comparison` say it is off and list nothing.
    mergeTrain: MergeTrain? = nil,
    // What each merge costs, per repo and day (crow#1982). Nil, the default:
    // `get-merge-numbers` answers with the evals only, and `list-sessions`
    // has no merge alerts.
    mergeNumbers: MergeNumbersService? = nil,
    // The web client's diagnostic log (crow#1801). Nil, the default, keeps a
    // test router off `~/.local/share/crow`: `web-diag` and `list-web-diag`
    // then answer with an application error. Production passes `.live`.
    webDiag: WebDiagLog? = nil,
    // Starts every ticket link (crow#1804). Nil, the default: the URL entry
    // points answer with an application error. Production passes `makeLiveDispatcher`'s.
    dispatcher: DeterministicDispatcher? = nil,
    // The log the Dispatch log page reads (crow#1805).
    // Nil, the default: `list-dispatch-log` answers with an application error.
    // Production passes `.live`, the one the dispatcher records into.
    dispatchLog: DispatchLog? = nil,
    // The machine heartbeat (crow#1821). Nil, the default: `machine-get`
    // reports the id and label with no destinations.
    machineHeartbeat: MachineHeartbeatService? = nil,
    // The live-state push (crow#1825). Nil, the default: `machine-get`
    // reports no fleet destinations and `machine-fleet-preview` answers with
    // an application error.
    fleetPush: FleetPushService? = nil,
    // The dispatch poller (crow#1824). Nil, the default: approve and decline
    // answer with an application error, and `machine-dispatch-get` reports
    // the opt-in with no poller state.
    machineDispatch: MachineDispatchService? = nil,
    // This machine's host sampler (crow#1832), shared with the heartbeat.
    // Nil, the default: the picker scores this machine with no sample, so
    // Automatic passes it over.
    hostSampler: HostResourceSampler? = nil,
    // Finds the operator's other Crows on Tailscale (ADR 0055). Nil, the
    // default: `machines-peers-get` answers with an application error.
    tailnetPeers: TailnetPeerService? = nil,
    // Every machine's build, and updating this one (ADR 0056). Nil, the
    // default: `machines-builds-get` and the `update-*` RPCs answer with an
    // application error.
    machineBuilds: MachineBuildsService? = nil,
    updates: UpdateService? = nil,
    // The release records and recipes (crow#2015). Nil, the default: every
    // `release-*` RPC answers with an application error, so a test router
    // stays off the operator's records. Production passes `.live`.
    releases: ReleaseRPC? = nil,
    // Push to devices with Crow closed (ADR 0053). Nil, the default: every
    // `push-*` RPC answers with an application error.
    webPush: WebPushService? = nil,
    // Webhooks for finished sessions (ADR 0054). Nil, the default: every
    // `webhook-*` RPC answers with an application error.
    webhooks: WebhookService? = nil,
    fallback: CommandRouter? = nil
) -> CommandRouter {
    // The machine picker (crow#1832): `machines-list`, `dispatch-send`, its own
    // verbs and `create-manager --host` share its key cache and pick log.
    let machinePicker = MachineHostPicker(devRoot: devRoot, sampler: hostSampler)
    // First-wins on a key collision. Groups are disjoint today; the uniquing
    // closure is the same one the pre-split merges used, so a future overlap
    // keeps the earlier registration rather than silently swapping bodies.
    var handlers: [String: CommandRouter.Handler] = [:]
    handlers.merge(
        makeSessionHandlers(
            appState: appState, store: store, git: git, devRoot: devRoot,
            cockpit: cockpit, tracker: tracker, sessionService: sessionService,
            autoRespond: autoRespond, agentRuntime: agentRuntime,
            // `new-session` asks the host check whether Codex can start on
            // the SDK here (crow#1872). No status service: it can't.
            sdkHost: { await agentRuntimeStatus?.status() }, sharedJobs: sharedJobs,
            mergeNumbers: mergeNumbers, awsSignIn: awsSignIn, releases: releases)
    ) { existing, _ in existing }
    handlers.merge(
        makeBoardHandlers(
            appState: appState, tracker: tracker,
            sessionService: sessionService, reviewSerializer: reviewSerializer, devRoot: devRoot,
            dispatcher: dispatcher,
            // An explicit `--runtime sdk` for a Codex review asks the host
            // check first (crow#1875), as `new-session` does.
            sdkHost: { await agentRuntimeStatus?.status() })
    ) { existing, _ in existing }
    handlers.merge(
        makeSnapshotHandlers(
            appState: appState, store: store, rebuildScorecard: rebuildScorecard, devRoot: devRoot,
            ciQueue: ciQueue, mergeTrain: mergeTrain, tracker: tracker)
    ) { existing, _ in existing }
    handlers.merge(makeSecretsHandlers(devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(
        makeLifecycleHandlers(
            appState: appState, store: store, sessionService: sessionService,
            jobScheduler: jobScheduler, sharedJobs: sharedJobs, tracker: tracker, devRoot: devRoot,
            // So does `create-manager --runtime sdk` for a Codex Manager.
            sdkHost: { await agentRuntimeStatus?.status() })
    ) { existing, _ in existing }
    handlers.merge(makeSharedJobHandlers(sharedJobs: sharedJobs, devRoot: devRoot)) { existing, _ in existing }
    // crow#1817: session merge modes and the shared merge gate.
    handlers.merge(
        makeAutonomyHandlers(appState: appState, tracker: tracker, devRoot: devRoot)
    ) { existing, _ in existing }
    // crow#1828: session snoozes.
    handlers.merge(makeSnoozeHandlers(sessionService: sessionService)) { existing, _ in existing }
    handlers.merge(
        makeTodoHandlers(
            appState: appState, store: store, sessionService: sessionService, devRoot: devRoot,
            dispatcher: dispatcher)
    ) { existing, _ in existing }
    handlers.merge(
        makeSettingsHandlers(
            versionUpdateService: versionUpdateService,
            machineBuilds: machineBuilds,
            corveilAutoUpdateService: corveilAutoUpdateService,
            devRoot: devRoot,
            soundLibrary: soundLibrary)
    ) { existing, _ in existing }
    handlers.merge(makeWorkspaceHandlers(appState: appState, devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(makeSkinHandlers(sources: skinSources, devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(makePageHandlers(appState: appState, devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(makeMCPTokenHandlers(devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(
        makeMCPConnectHandlers(
            devRoot: devRoot, httpHost: httpHost, httpPort: httpPort, seenOrigin: seenOrigin)
    ) { existing, _ in existing }
    handlers.merge(makeCorveilHandlers(appState: appState, devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(
        makeCorveilConnectionHandlers(cache: corveilOrgCache, devRoot: devRoot)
    ) { existing, _ in existing }
    handlers.merge(
        makeCorveilProvisioningHandlers(cache: corveilOrgCache, devRoot: devRoot)
    ) { existing, _ in existing }
    handlers.merge(makeCorveilMigrationHandlers(devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(makeBackfillHandlers(devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(makeTuiHandlers(appState: appState, tuiRecorder: tuiRecorder)) { existing, _ in existing }
    handlers.merge(makeReviewHandlers(appState: appState, devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(
        makeAgentRuntimeHandlers(
            status: agentRuntimeStatus, appState: appState, agentRuntime: agentRuntime, sessionService: sessionService)
    ) { existing, _ in existing }
    handlers.merge(makeClaudeAuthHandlers(service: claudeAuth)) { existing, _ in existing }
    handlers.merge(makeAWSSignInHandlers(service: awsSignIn)) { existing, _ in existing }
    handlers.merge(makeAgentEventsHandlers(store: agentEventStore, appState: appState)) { existing, _ in existing }
    handlers.merge(makeCIQueueHandlers(controller: ciQueue, devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(makeMergeTrainHandlers(train: mergeTrain, devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(makeMergeNumbersHandlers(service: mergeNumbers)) { existing, _ in existing }
    handlers.merge(
        makeInboxHandlers(
            store: store, devRoot: devRoot, sharedJobs: sharedJobs, mergeNumbers: mergeNumbers, releases: releases)
    ) { existing, _ in existing }
    handlers.merge(makeReleaseHandlers(releases: releases)) { existing, _ in existing }
    handlers.merge(makeFlagHandlers(appState: appState, store: store, devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(makeMachineHandlers(heartbeat: machineHeartbeat, fleet: fleetPush, devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(
        makeMachineDispatchHandlers(service: machineDispatch, devRoot: devRoot, picker: machinePicker)
    ) { existing, _ in existing }
    handlers.merge(makeMachinePickerHandlers(picker: machinePicker)) { existing, _ in existing }
    handlers.merge(makeMachineDoctorHandlers(doctor: MachineDoctor(
        devRoot: devRoot, identity: .shared, httpPort: httpPort,
        host: .live(
            devRoot: devRoot, heartbeat: machineHeartbeat, runtime: agentRuntimeStatus, update: versionUpdateService)
    ))) { existing, _ in existing }
    handlers.merge(makeTailnetPeerHandlers(service: tailnetPeers)) { existing, _ in existing }
    handlers.merge(makeMachineBuildsRPCHandlers(service: machineBuilds)) { existing, _ in existing }
    handlers.merge(makeUpdateHandlers(service: updates)) { existing, _ in existing }
    handlers.merge(makeWebDiagHandlers(log: webDiag)) { existing, _ in existing }
    handlers.merge(makeStartWorkHandlers(
        devRoot: devRoot, sdkHost: { await agentRuntimeStatus?.status() })) { existing, _ in existing }
    // crow#1988: what New says a link is, and the agents it offers.
    handlers.merge(
        makeStartPreviewHandlers(
            appState: appState, devRoot: devRoot, agentRuntime: agentRuntime,
            sdkHost: { await agentRuntimeStatus?.status() })
    ) { existing, _ in existing }
    // crow#1823: a ticketless child session that owns its next PR.
    handlers.merge(
        makeChildSpawnHandlers(
            appState: appState, store: store, devRoot: devRoot, agentRuntime: agentRuntime,
            sessionService: sessionService, notifyAgent: agentNotifier(autoRespond),
            sdkHost: { await agentRuntimeStatus?.status() })
    ) { existing, _ in existing }
    handlers.merge(makeWebPushHandlers(service: webPush)) { existing, _ in existing }
    handlers.merge(makeWebhookHandlers(service: webhooks, devRoot: devRoot)) { existing, _ in existing }
    handlers.merge(makeDispatchLogHandlers(log: dispatchLog)) { existing, _ in existing }
    // crow#1832: `create-manager` with `host` starts the Manager on the
    // machine it names or the picker chooses; without it, as before.
    if let createManager = handlers["create-manager"] {
        handlers["create-manager"] = makeCreateManagerHostRoute(
            original: createManager, picker: machinePicker,
            workspaceContext: { raw in
                guard let raw, let id = UUID(uuidString: raw) else { return nil }
                return await MainActor.run {
                    appState.sessions.first { $0.id == id }?.managerWorkspaceTag?.uuidString
                }
            })
    }
    // crow#1941: `spawn-child` with `host` starts a session with no parent
    // on the machine it names; without it, as before.
    if let spawnChild = handlers["spawn-child"] {
        handlers["spawn-child"] = makeSpawnChildHostRoute(original: spawnChild, picker: machinePicker)
    }
    return CommandRouter(handlers: handlers, fallback: fallback)
}
