import Foundation
import CrowCore
import CrowIPC
import CrowPersistence

/// The RPC command router for the Crow engine, extracted from `AppDelegate` so
/// both the macOS app and the `crowd` daemon can build the same handler set
/// (CROW-581 headless-engine migration). Host-only touchpoints go through
/// `EngineContext.hostBridge`. Config I/O closures stay on the context
/// (callers still inject them) even though `get-config`/`set-config` live
/// only on the daemon after CROW-1174.
@MainActor
public struct EngineContext {
    public let appState: AppState
    public let store: JSONStore
    public let sessionService: SessionService
    public let issueTracker: IssueTracker?
    public let telemetryPort: UInt16?
    public let devRoot: String
    public let hostBridge: HostBridge
    public let loadConfig: @Sendable () async -> (String, AppConfig)?
    public let applyConfig: @Sendable (AppConfig) async -> AppConfig?
    /// crowd's SDK runtime supervisor (crow#1618): starts, reattaches to and
    /// stops the detached runner of each SDK session. Nil where there is none
    /// (the app's router, tests); SDK sessions then report a stopped runner.
    public let agentRuntime: (any AgentRuntimeControl)?
    /// SDK sessions' open requests, from #1619's projection (crow#1623).
    /// `answer-question` and `approve` read them. Nil where there is no event
    /// store; those verbs then refuse SDK sessions.
    public let agentRequests: (any AgentRuntimeRequestSource)?

    public init(
        appState: AppState,
        store: JSONStore,
        sessionService: SessionService,
        issueTracker: IssueTracker?,
        telemetryPort: UInt16?,
        devRoot: String,
        hostBridge: HostBridge,
        loadConfig: @escaping @Sendable () async -> (String, AppConfig)?,
        applyConfig: @escaping @Sendable (AppConfig) async -> AppConfig?,
        agentRuntime: (any AgentRuntimeControl)? = nil,
        agentRequests: (any AgentRuntimeRequestSource)? = nil
    ) {
        self.appState = appState
        self.store = store
        self.sessionService = sessionService
        self.issueTracker = issueTracker
        self.telemetryPort = telemetryPort
        self.devRoot = devRoot
        self.hostBridge = hostBridge
        self.loadConfig = loadConfig
        self.applyConfig = applyConfig
        self.agentRuntime = agentRuntime
        self.agentRequests = agentRequests
    }
}

/// Builds the engine's `CommandRouter`. This function is a thin assembler
/// (CROW-1174): it captures `EngineContext` deps, merges per-concern handler
/// maps, and returns `CommandRouter(handlers:)`. Each live verb group lives
/// in its own `Engine*RPCHandlers.swift` file so Swift's type-checker solver
/// budget isn't spent on one giant dictionary literal — and so
/// `scripts/check-cli-parity.sh` can glob every registration file.
///
/// Method names the daemon already registers are **not** registered here.
/// `crowd` is built with `fallback: makeEngineRouter(ctx)`, so a shadowed
/// copy would be unreachable and would drift (ADR 0016). The live fallback
/// surface is session reads + ticket metadata, `list-worktrees`, terminals,
/// links, and `hook-event`.
@MainActor
public func makeEngineRouter(_ ctx: EngineContext) -> CommandRouter {
    let hookDebug = ProcessInfo.processInfo.environment["CROW_HOOK_DEBUG"] == "1"
    // First-wins on a key collision. Groups are disjoint today; the uniquing
    // closure is the same one the daemon's pre-split merges used, so a future
    // overlap keeps the earlier registration rather than silently swapping bodies.
    var handlers: [String: CommandRouter.Handler] = [:]
    // One input route for every RPC that writes to an agent (crow#1623). It
    // counts what reaches an SDK session's agent in the session's attention
    // record (crow#1812). The operator's own messages wake a snoozed session
    // (crow#1828).
    let inputRouter = AgentInputRouter(
        appState: ctx.appState, runtime: ctx.agentRuntime, requests: ctx.agentRequests,
        attention: ctx.sessionService.attention, snooze: ctx.sessionService.snooze)
    handlers.merge(
        makeEngineSessionHandlers(
            appState: ctx.appState, store: ctx.store,
            sessionService: ctx.sessionService, tracker: ctx.issueTracker,
            agentRuntime: ctx.agentRuntime)
    ) { existing, _ in existing }
    handlers.merge(
        makeEngineTerminalHandlers(
            appState: ctx.appState, store: ctx.store,
            sessionService: ctx.sessionService,
            telemetryPort: ctx.telemetryPort, devRoot: ctx.devRoot,
            inputRouter: inputRouter)
    ) { existing, _ in existing }
    handlers.merge(makeEngineLinkHandlers(appState: ctx.appState, store: ctx.store, loadConfig: ctx.loadConfig)
    ) { existing, _ in existing }
    // Second-PR offers (crow#1833).
    handlers.merge(
        makeEnginePROfferHandlers(appState: ctx.appState, store: ctx.store, loadConfig: ctx.loadConfig)
    ) { existing, _ in existing }
    // Settle a session as done for now (crow#1827).
    handlers.merge(
        makeEngineSettleHandlers(
            appState: ctx.appState, sessionService: ctx.sessionService, loadConfig: ctx.loadConfig)
    ) { existing, _ in existing }
    handlers.merge(
        makeEngineHookHandlers(
            appState: ctx.appState, store: ctx.store,
            sessionService: ctx.sessionService, hostBridge: ctx.hostBridge,
            hookDebug: hookDebug)
    ) { existing, _ in existing }
    handlers.merge(makeEngineChatHandlers(
        appState: ctx.appState, inputRouter: inputRouter,
        managerRuntimeFolder: { [service = ctx.sessionService] in service.managerRuntimeCwd($0) }
    )) { existing, _ in existing }
    // crowd sets the SDK message queue (crow#1631) on SessionService; a router
    // built without one (tests, the app) gets its own over this route.
    let agentQueue = ctx.sessionService.agentQueue ?? {
        let queue = AgentMessageQueue(appState: ctx.appState, store: ctx.store, router: inputRouter)
        ctx.sessionService.agentQueue = queue
        return queue
    }()
    // `interrupt --with-children` is behind the threads.children trial (crow#1831).
    let childrenEnabled: @Sendable () async -> Bool = { [loadConfig = ctx.loadConfig] in
        guard let (_, config) = await loadConfig() else { return false }
        return ExperimentFlags.isOn(.threadsChildren, in: config)
    }
    handlers.merge(
        makeEngineAgentInputHandlers(inputRouter: inputRouter, queue: agentQueue, childrenEnabled: childrenEnabled)
    ) { existing, _ in existing }
    handlers.merge(
        makeEngineAgentComposerHandlers(
            appState: ctx.appState, store: ctx.store, queue: agentQueue, runtime: ctx.agentRuntime)
    ) { existing, _ in existing }
    return CommandRouter(handlers: handlers)
}
