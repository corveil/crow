import Foundation
import CrowClaude
import CrowCodex
import CrowCore
import CrowAntigravity
import CrowCursor
import CrowGit
import CrowGrok
import CrowMuse
import CrowPersistence
import CrowProvider
import CrowTerminal

/// Manager-session lifecycle + AI-gateway resolution (CROW-1113), extracted from
/// `SessionService`. Owns ensure/restart/create-Manager, the Manager launch
/// command + hook config + gateway env writes, the Cursor/Grok/Antigravity/Muse MCP bridge sync, the
/// exit monitor, and the pure workspace-gateway match rules (CROW-402/891/969).
/// Behavior-preserving: same launch-command shape, same per-agent gateway/hook
/// gating, same two-lookup workspace match. Reaches `appState`, the shared
/// **injected** `JSONStore`, and the shared launch-gate / `prepareTerminal`
/// primitives through an unowned back-reference (ADR 0012 / #728).
///
/// KNOWN LIMITATION (#861 review r10, deferred — carried over verbatim in
/// `writeManagerHookConfig`): running Grok as the Manager double-fires hook
/// events, because a prior Claude Manager's devRoot `.claude/settings.local.json`
/// (same fixed `managerSessionID`, same event names) fires alongside Grok's own
/// `.grok/hooks/crow.json`. Left as-is here (the wholesale-removal + concurrent-
/// live-Claude-Manager reasons are on the method); this split does not "fix" it.
@MainActor
final class ManagerSessionController {
    unowned let owner: SessionService
    var appState: AppState { owner.appState }
    var store: JSONStore { owner.store }
    private var telemetryPort: UInt16? { owner.telemetryPort }

    init(owner: SessionService) { self.owner = owner }

    // SDK Managers (crow#1634, `ManagerSDKRuntime.swift`).
    /// The SDK runtime settings a new Manager's runtime is read from. Tests
    /// replace it, so they never read the live config (ADR 0012).
    var sdkSettings: @MainActor () -> SDKRuntimeSettings = {
        ConfigStore.loadDevRoot().flatMap { ConfigStore.loadConfig(devRoot: $0) }?.sdkRuntime ?? SDKRuntimeSettings()
    }
    var sdkTiming = ManagerSDKTiming()
    /// Each SDK Manager's launch in flight (start, then its brief), so the
    /// `create-manager` RPC can wait for what the runner acknowledged.
    var sdkLaunches: [UUID: Task<ManagerSDKLaunchOutcome, Never>] = [:]
    /// SDK Managers being started or restarted: their runner's `stopped`
    /// on the way is not an exit.
    var sdkLaunching: Set<UUID> = []
    /// Whether crowd's supervisor has reattached the runners a previous crowd
    /// left, and restart recovery has run (`markSDKRuntimeReady`). No SDK
    /// Manager's runner starts before that: a start could miss the runner
    /// this Manager already has.
    var sdkRuntimeReady = false
    /// Launches waiting for ``sdkRuntimeReady``.
    var sdkReadyWaiters: [CheckedContinuation<Void, Never>] = []

    // MARK: - Ensure / restart Manager
    public func ensureManagerSession(devRoot: String) {
        let managerID = AppState.managerSessionID
        // Configured Manager agent — used both for new sessions and to
        // refresh an existing Manager whose agent setting changed across
        // launches (CROW-433). The running tmux terminal is left alone; the
        // updated `agentKind` is picked up on next Manager respawn.
        let configuredKind = appState.agentKind(for: .manager)
        if let existingIdx = appState.sessions.firstIndex(where: { $0.id == managerID }) {
            // Defense-in-depth: `hydrateState` already migrates a legacy `.work`
            // primary Manager before this runs, but migrate here too in case the
            // session was created/mutated via another path.
            if SessionService.migrateLegacyManagerKind(&appState.sessions) {
                store.mutate { data in
                    _ = SessionService.migrateLegacyManagerKind(&data.sessions)
                }
            }
            // Pick up agent-setting changes for next respawn. Drop the prior
            // harness conversation id so cold start cannot pass a Cursor
            // chatId to `claude --resume` (CROW-1281 review).
            if SessionService.reconcilePrimaryManagerAgentKind(
                &appState.sessions[existingIdx], configuredKind: configuredKind) {
                let updated = appState.sessions[existingIdx]
                store.mutate { data in
                    if let i = data.sessions.firstIndex(where: { $0.id == managerID }) {
                        data.sessions[i].agentKind = updated.agentKind
                        data.sessions[i].harnessConversationID = updated.harnessConversationID
                    }
                }
            }
        } else {
            // A new primary takes `sdkRuntime.byKind.manager` (crow#1634).
            let manager = Session(
                id: managerID,
                name: "Manager",
                status: .active,
                kind: .manager,
                agentKind: configuredKind,
                agentRuntime: newManagerRuntime(agentKind: configuredKind)
            )
            appState.sessions.insert(manager, at: 0)

            store.mutate { data in
                if !data.sessions.contains(where: { $0.id == managerID }) {
                    data.sessions.insert(manager, at: 0)
                }
            }
        }

        // An SDK primary with no SDK runtime in this process (the app,
        // tests) can't run: it goes back to its terminal, resuming the same
        // conversation (crow#1634).
        if owner.agentRuntime == nil, usesSDK(managerID) {
            _ = try? owner.runtimeSwitch.finishOnTerminal(managerID, openTerminal: false)
        }
        let onSDK = usesSDK(managerID)

        // Ensure manager has a terminal. An SDK Manager has none: its runner
        // starts below.
        if !onSDK, appState.terminals(for: managerID).isEmpty,
           let session = appState.sessions.first(where: { $0.id == managerID }) {
            createManagerTerminal(session: session, cwd: devRoot)
        }

        // Select Manager on launch (selectedSessionID isn't persisted)
        if appState.selectedSessionID == nil {
            appState.selectedSessionID = managerID
        }

        // (Re)arm the exit monitor so the "Manager process exited" banner
        // reappears under the shared xterm.js cockpit (#558). Covers fresh
        // launch, hydrate/adopt relaunch, and `restartManager` (which routes
        // back through here). An SDK Manager's flag follows its runner
        // (`sdkRunnerStatusChanged`).
        if onSDK {
            TmuxBackend.shared.stopManagerExitMonitor()
        } else {
            armManagerExitMonitor()
        }
        // Every SDK Manager's runner, the primary's and the extras': started
        // once crowd has reattached the runners a previous crowd left (until
        // then `markSDKRuntimeReady` starts them), so a runner still running
        // is kept rather than doubled.
        startSDKManagers()
    }

    /// Move the primary Manager's saved agent pane to the development root
    /// (crow#1348). Returns whether anything moved.
    ///
    /// `ensureManagerSession` creates the primary's terminal at `devRoot` only
    /// when it has none, and every later boot rebuilds the saved row in its
    /// saved folder. A `crowd` that ever started without a configured root
    /// (its process CWD, e.g. the crow checkout the desktop app spawns it
    /// from, or the folder it ran in before the setup wizard wrote the
    /// pointer) therefore kept the Manager there for good. The `/crow-*`
    /// skills live in `{devRoot}/.claude/skills/`, so Claude Code there
    /// answered "unknown command" for `/crow-workspace` and the board's
    /// **Work on**.
    ///
    /// Call it once at boot, **before** `takeOverTerminalSurfaces`: the
    /// takeover's `refreshManagerLaunchCommands` then makes its launch writes
    /// (hooks, folder trust, gateway env) in the development root, not the
    /// stale folder, and its per-terminal rebuild registers a new window there.
    /// Called after the takeover, the rebuild already queued for the old row
    /// would adopt or relaunch it in the old folder and write it back.
    ///
    /// The pane keeps its terminal id and gets `cwd = devRoot` and no binding,
    /// so the takeover opens a fresh window rather than adopting the old one.
    /// On a warm restart that old window is still running the agent in the
    /// old folder: it is killed first, verified by its owner tag. The new
    /// window resumes the same conversation by id (`managerCommand`), which
    /// Claude Code finds from any folder since 2.1.223.
    ///
    /// Does nothing when the root isn't configured (`devRootConfigured` false,
    /// `crowd` on its process CWD): that would only move the Manager from one
    /// wrong folder to another. Leaves the primary's Shell tabs and every extra
    /// Manager (whose `.crow/managers/<uuid>` folder is intentional, CROW-1281)
    /// alone, and deletes nothing in the old folder: its
    /// `.claude/settings.local.json` may belong to a real project.
    @discardableResult
    func reconcilePrimaryManagerCwd(devRoot: String, devRootConfigured: Bool) -> Bool {
        guard devRootConfigured else { return false }
        let root = devRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !root.isEmpty else { return false }
        let managerID = AppState.managerSessionID
        guard let session = appState.sessions.first(where: { $0.id == managerID }),
              var terminals = appState.terminals[managerID], !terminals.isEmpty else { return false }
        var moved: Set<UUID> = []
        for i in terminals.indices where terminals[i].isAgentSurface(session: session) {
            let saved = terminals[i]
            guard !Self.isSameDirectory(saved.cwd, root) else { continue }
            let killed = owner.ownedWindowKiller(saved)
            terminals[i].cwd = root
            terminals[i].tmuxBinding = nil
            moved.insert(saved.id)
            CrowLog.info("[CrowTelemetry manager:cwd-reconciled from=\(saved.cwd) to=\(root) "
                + "terminal=\(saved.id) killed_windows=\(killed)] (crow#1348)")
        }
        guard !moved.isEmpty else { return false }
        appState.terminals[managerID] = terminals
        // The pane's previous agent is gone or about to be replaced: its
        // SessionStart must not read as "composer ready" (CROW-1233 review).
        appState.resetHookStateForAgentRelaunch(sessionID: managerID)
        store.mutate { data in
            for i in data.terminals.indices where moved.contains(data.terminals[i].id) {
                data.terminals[i].cwd = root
                data.terminals[i].tmuxBinding = nil
            }
        }
        return true
    }

    /// Whether two folder paths name the same directory: `.`/`..`, a trailing
    /// slash and symlinks (macOS `/tmp` → `/private/tmp`) don't count as a
    /// difference, so a Manager already at its root is never relaunched.
    nonisolated static func isSameDirectory(_ a: String, _ b: String) -> Bool {
        func canonical(_ path: String) -> String {
            URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        }
        return canonical(a) == canonical(b)
    }

    /// Start the `TmuxBackend` poll that flips `appState.managerProcessExited`
    /// when the Manager's agent process exits (#558). Idempotent — the backend
    /// cancels any prior monitor. No-op until the Manager terminal row exists;
    /// the poll itself tolerates the tmux binding being registered slightly
    /// later by the async `rebuildAllSurfaces` adopt path.
    func armManagerExitMonitor() {
        let managerID = AppState.managerSessionID
        guard let managerTerminal = appState.terminals(for: managerID).first else { return }
        TmuxBackend.shared.startManagerExitMonitor(id: managerTerminal.id) { [weak self] in
            guard let self, !self.appState.managerProcessExited else { return }
            self.appState.managerProcessExited = true
        }
    }

    /// Relaunch the Manager's `claude` process in place after it has exited
    /// (crash, kill, OOM). The Manager session row and `AppState.managerSessionID`
    /// are preserved — only the dead terminal/surface is torn down and replaced.
    ///
    /// Tears down the existing terminal surface, drops the stale terminal row from
    /// both memory and disk, clears the exited flag, then re-runs
    /// `ensureManagerSession` which recreates a fresh Manager terminal (new
    /// terminal UUID) using the current remote-control / auto-permission args.
    public func restartManager(devRoot: String) {
        let managerID = AppState.managerSessionID
        // An SDK Manager restarts its runner, resuming the same conversation.
        if usesSDK(managerID), owner.agentRuntime != nil {
            restartSDKManager()
            return
        }
        let terminals = appState.terminals(for: managerID)
        // Fall back to a dead terminal's cwd if the caller's devRoot is empty.
        let resolvedDevRoot = devRoot.isEmpty ? (terminals.first?.cwd ?? devRoot) : devRoot

        // Stop the exit monitor before tearing down the window so the imminent
        // kill-window isn't mistaken for anything, and the fresh agent launch
        // is observed from scratch. `ensureManagerSession` re-arms it (#558).
        TmuxBackend.shared.stopManagerExitMonitor()

        for terminal in terminals {
            TerminalRouter.destroy(terminal)
        }
        appState.terminals.removeValue(forKey: managerID)
        appState.remoteControlActiveTerminals.subtract(terminals.map(\.id))
        store.mutate { data in
            data.terminals.removeAll { $0.sessionID == managerID }
        }

        appState.managerProcessExited = false
        // The pane is gone; drop the previous process's SessionStart so
        // sendToManager cannot treat stale hookEvents as "composer ready"
        // (CROW-1233 review).
        appState.resetHookStateForAgentRelaunch(sessionID: managerID)
        CrowLog.info("[CrowTelemetry manager:restart]")

        // Session row still exists, so this only recreates the terminal.
        ensureManagerSession(devRoot: resolvedDevRoot)
    }

    /// Build the shell command for a Manager terminal, dispatched through
    /// the registered agent for `session.agentKind`. Managers launch their
    /// agent CLI directly as the terminal's shell command. Used by both
    /// fresh-terminal creation and the hydrate rebuild so the per-session
    /// `--name` label (and equivalent flags on other agents) has a single
    /// source. `internal` for unit testing (CROW-433).
    ///
    /// `cwd` is the Manager terminal's working directory. Extra Claude Managers
    /// whose cwd is an isolated identity dir get `--add-dir=<devRoot>` so tools
    /// still see the real tree (CROW-1281). The `=` form is required: Claude's
    /// `--add-dir <directories...>` is variadic, so a following positional
    /// (the Scratch brief) is parsed as another directory (CROW-1329). Nil cwd
    /// skips that suffix — tests of the Remote Control `--name` label do not
    /// need it. `devRoot` overrides the live pointer for tests.
    func managerCommand(for session: Session, cwd: String? = nil, devRoot: String? = nil) -> String {
        let agentKind = session.agentKind
        let resolved = AgentRegistry.shared.agent(for: agentKind)
            ?? AgentRegistry.shared.defaultAgent
        var cmd: String
        if let codexAgent = resolved as? OpenAICodexAgent {
            // CROW-1407: a Codex Manager routes through its gateway (a tagged
            // Manager's workspace's, or none — CROW-1478; an untagged one's
            // managerGateway) when that gateway opted Codex in. The command
            // is persisted as the terminal's `command`, so it carries only
            // the non-secret overrides; the paste sites
            // (`prepareTerminal`, `rehydrateTerminalSurface`,
            // `pasteDeferredLaunch`) type the key export in front of it.
            cmd = codexAgent.managerLaunchCommand(
                sessionName: session.name,
                remoteControlEnabled: appState.remoteControlEnabled,
                autoPermissionMode: appState.managerAutoPermissionMode,
                telemetryPort: telemetryPort,
                conversationID: session.harnessConversationID,
                gatewayRoute: owner.codexGatewayRoute(for: session))
        } else if let claude = resolved as? ClaudeCodeAgent {
            // A Manager that ran on the SDK runtime comes back in the mode it
            // ran in there (crow#1634), as a work session does.
            cmd = claude.managerLaunchCommand(
                sessionName: session.name,
                remoteControlEnabled: appState.remoteControlEnabled,
                autoPermissionMode: appState.managerAutoPermissionMode,
                telemetryPort: telemetryPort,
                conversationID: session.harnessConversationID,
                permissionMode: Self.resumedPermissionMode(session))
        } else if let agent = resolved {
            cmd = agent.managerLaunchCommand(
                sessionName: session.name,
                remoteControlEnabled: appState.remoteControlEnabled,
                autoPermissionMode: appState.managerAutoPermissionMode,
                telemetryPort: telemetryPort,
                conversationID: session.harnessConversationID
            )
        } else {
            // No agent registered (only happens in tests that skip
            // AgentRegistry setup). Fall back to the legacy Claude command so
            // pre-CROW-433 tests keep producing the same output.
            let claudePath = SessionService.findClaudeBinary() ?? "claude"
            let suffix = ClaudeLaunchArgs.resumeSuffix(session.harnessConversationID)
                + ClaudeLaunchArgs.argsSuffix(
                    remoteControl: appState.remoteControlEnabled,
                    sessionName: session.name,
                    autoPermissionMode: appState.managerAutoPermissionMode,
                    permissionMode: Self.resumedPermissionMode(session)
                )
            // CROW-402: prefix the command with the Manager's own gateway (a
            // tagged Manager's workspace's, or none; an untagged one's
            // AppConfig.managerGateway — CROW-1382, CROW-1478) so the initial
            // launch overrides any global ~/.zshrc export. The
            // matching settings.local.json `env` block (for manual re-runs) is
            // written by the terminal-creation / hydrate paths, which own the
            // devRoot write site — keeping this builder pure.
            cmd = ClaudeLaunchArgs.gatewayEnvPrefix(
                managerGatewayResolved(sessionID: session.id, workspaceTag: session.managerWorkspaceTag))
                + claudePath + suffix
        }
        if let cwd,
           let extra = ManagerIdentity.additionalDirectory(
                for: session, cwd: cwd, devRoot: devRoot ?? ConfigStore.loadDevRoot()) {
            cmd += " --add-dir=\(ClaudeLaunchArgs.shellQuote(extra))"
        }
        return cmd
    }

    /// Write the Manager's gateway `env` block to `{devRoot}/.claude/settings.local.json`
    /// (or clear it when unset) so manual `claude` re-runs in the Manager terminal
    /// inherit the same routing as the initial launch (CROW-402). `managerKind` gates
    /// the bearer: a non-Claude Manager (Grok/Codex) compat-loads this file, so it
    /// gets `resolved: nil` — clearing any prior Claude Manager's token rather than
    /// re-applying it into another vendor's env on every hydrate (#861 review r17/r18,
    /// Yellow 2). Scoped to compat-loaders: a Cursor/OpenCode/Antigravity Manager
    /// never reads this file, so it's left untouched (no per-hydrate rewrite churn).
    /// Mirrors the `createManagerTerminal` write site.
    func writeManagerGatewayEnv(managerKind: AgentKind) {
        guard let devRoot = ConfigStore.loadDevRoot() else { return }
        writeManagerGatewayEnv(managerKind: managerKind, dirPath: devRoot, sessionID: AppState.managerSessionID)
    }

    /// Write (or clear) the Manager gateway env block at `dirPath`. Extra
    /// Managers isolate their cwd (CROW-1281); the env must follow the terminal,
    /// not always the shared `{devRoot}`. `workspaceTag` is the Manager's
    /// ``Session/managerWorkspaceTag`` (CROW-1382) — nil for the primary and
    /// for untagged extras, which keep `AppConfig.managerGateway`. A tagged
    /// Manager whose workspace has no gateway gets its env block cleared
    /// (CROW-1478). `sessionID` is the Manager's own id, sent as
    /// `X-Crow-Session` (CROW-1476).
    func writeManagerGatewayEnv(
        managerKind: AgentKind, dirPath: String, sessionID: UUID, workspaceTag: UUID? = nil
    ) {
        if managerKind == .claudeCode {
            ClaudeHookConfigWriter.writeGatewayEnv(
                dirPath: dirPath,
                resolved: managerGatewayResolved(sessionID: sessionID, workspaceTag: workspaceTag),
                toolEnvScriptPath: owner.toolEnvScriptPath)
        } else if SessionService.readsClaudeCompatSettings(managerKind) {
            ClaudeHookConfigWriter.writeGatewayEnv(
                dirPath: dirPath, resolved: nil, toolEnvScriptPath: owner.toolEnvScriptPath)
        }
    }

    /// Write the Manager's Claude Code hook config into `dirPath`'s
    /// `.claude/settings.local.json` so `crow hook-event` fires for the Manager
    /// and its sidebar activity dot lights up (#539). Idempotent. Call it
    /// wherever the Manager's config is (re)established — terminal creation AND
    /// the hydrate path — because `createManagerTerminal` is skipped when a
    /// Manager terminal is merely restored from a prior launch, so a Manager
    /// that predates hooks (or any existing one) would otherwise never get them.
    /// Takes effect on the Manager's next `claude` (re)launch, since Claude Code
    /// reads hooks at startup. Written before any gateway-env write so the
    /// latter's 0o600 re-apply stays the final write.
    func writeManagerHookConfig(for session: Session, dirPath: String) {
        // A Cursor Manager launching → sync its global Jira MCP (covers the
        // Manager "+" picker one-shot override, which sets agentKind without
        // mutating config). Independent of the crow-binary resolution below, so
        // it isn't skipped just because hook-config can't be written.
        if session.agentKind == .cursor {
            syncCursorMCPBridge()
        }
        if session.agentKind == .grok {
            syncGrokMCPBridge()
        }
        if session.agentKind == .antigravity {
            syncAntigravityMCPBridge()
        }
        if session.agentKind == .muse {
            syncMuseMCPBridge()
        }
        // Clean up any hook config a *previous* Manager agent left in dirPath, so
        // switching the Manager's agent (e.g. Cursor → Claude) doesn't leave a
        // stale `.cursor/hooks.json` pointing at a dead manager UUID. The
        // devRoot isn't a deleted worktree, so nothing else reaps it. Idempotent
        // — no-ops when a sibling agent never wrote here.
        //
        // Runs BEFORE the `crowPath` guard (#829 review round 9, Green 3): the
        // cleanup depends only on `dirPath`/`session.agentKind`, so if
        // `findCrowBinary` misses, switching Cursor → Claude must still reap the
        // stale `.cursor/hooks.json` — otherwise the leak this loop exists to
        // prevent survives exactly when the guard bails. It removes only *other*
        // agents' configs, so ordering it ahead of our own write is safe.
        //
        // Claude is skipped from this loop — but NOT because a stale Claude config
        // is inert. For a **Grok** Manager it is not: Grok compat-loads the
        // devRoot's `.claude/settings.local.json` (the same fact that makes
        // `stripGrokConfigFromReviewClone` / `stripPriorCompatHooksForGrokHandoff`
        // strip it on the review + handoff paths). It's skipped because Claude's
        // `removeHookConfig` is wholesale — it drops the entire managed event key,
        // taking any user's hand-authored devRoot Manager hook under that name with
        // it (unlike Cursor's marker-scoped removal) — and the devRoot commonly
        // holds exactly such user config, so auto-stripping on every Manager boot
        // would risk dropping it.
        //
        // KNOWN LIMITATION (#861 review r10, deferred): running Grok as the Manager
        // therefore double-fires — the prior Claude Manager's devRoot
        // `.claude/settings.local.json` (same fixed managerSessionID, same event
        // names) fires alongside Grok's own `.grok/hooks/crow.json`. Left as-is for
        // the wholesale-removal reason above, and because a *concurrent* live Claude
        // Manager in the same devRoot (`crow create-manager --agent grok` beside a
        // Claude primary) has load-bearing hooks we must not strip — so a blanket
        // extension would break that. Mitigation if it bites: clear the devRoot
        // `.claude/settings.local.json` by hand when switching the Manager to Grok.
        for other in AgentRegistry.shared.allAgents()
            where other.kind != session.agentKind && other.kind != .claudeCode {
            other.hookConfigWriter.removeHookConfig(worktreePath: dirPath)
        }
        guard let agent = AgentRegistry.shared.agent(for: session.agentKind),
              let crowPath = owner.managerCrowBinary() else { return }
        do {
            try agent.hookConfigWriter.writeHookConfig(
                worktreePath: dirPath,
                sessionID: session.id,
                crowPath: crowPath
            )
        } catch {
            CrowLog.info("[SessionService] Failed to write Manager hook config for session \(session.id.uuidString): \(error.localizedDescription)")
        }
    }

    /// Sync the user's Jira MCP into Cursor's global `mcp.json` when a Cursor
    /// agent is actually launching — the strongest "Cursor is in use" signal
    /// (#829 review). Called from every Cursor launch path (worker auto-launch,
    /// Manager, handoff, and the brand-new-terminal paste in `AgentLaunch`) so
    /// it fires for Cursor selected via config, `handoff-agent`, or the Manager
    /// picker alike; a CI box that merely ships a binary named `agent` never
    /// launches a Crow Cursor session, so the user's token is never copied
    /// there. Idempotent + marker-guarded — safe to call every launch.
    ///
    /// Dispatched off the main actor: reading a possibly-multi-MB
    /// `~/.claude.json` and writing `~/.cursor/mcp.json` must not block the UI.
    /// The write is global and self-heals on the next launch, so fire-and-forget
    /// is acceptable.
    ///
    /// Fires for `.review` sessions too, by deliberate decision (#829 review
    /// round 11, Green 3): a Cursor review of an untrusted PR loads the user's
    /// Jira MCP and — via `--force --approve-mcps` — auto-approves it, so a
    /// prompt injection in the diff has an authenticated `jira_*` write path.
    /// We accept this as parity with the shipped Claude posture rather than a
    /// Cursor-specific hole: Claude reviews already run with the user-scope
    /// `jira` server from `~/.claude.json` applied to every project (Claude
    /// never scopes MCP per session-kind either). The attacker-controlled
    /// *config layer* in the clone is neutralized separately by
    /// `stripCursorConfigFromReviewClone`; scoping the user's *own* convenience
    /// MCP out of reviews would be a cross-agent policy change, tracked
    /// independently if we decide review sessions should drop user MCP servers.
    func syncCursorMCPBridge() {
        Task.detached(priority: .utility) {
            CursorMCPConfigWriter.bridgeJiraMCPDefault()
        }
    }

    /// Sync the user's Jira MCP into Grok's global `config.toml` when a Grok
    /// agent is actually launching — same launch-gated posture as Cursor
    /// (CROW-1205). A box that merely has `grok` on PATH never gets the token
    /// copy. Off-main + fire-and-forget: the write is global and self-heals.
    func syncGrokMCPBridge() {
        Task.detached(priority: .utility) {
            GrokMCPConfigWriter.bridgeJiraMCPDefault()
        }
    }

    /// Sync the user's Jira MCP into Antigravity's global `mcp_config.json` when
    /// an Antigravity agent is actually launching — same launch-gated posture as
    /// Cursor (#829) / Grok (CROW-1205). A box that merely has `agy` on PATH
    /// never gets the token copy. Off-main + fire-and-forget: the write is
    /// global and self-heals.
    func syncAntigravityMCPBridge() {
        Task.detached(priority: .utility) {
            AntigravityMCPConfigWriter.bridgeJiraMCPDefault()
        }
    }

    /// Sync the user's Jira MCP into Muse's global `settings.json` when a Muse
    /// agent is actually launching — same launch-gated posture as Cursor
    /// (#829) / Grok (CROW-1205) / Antigravity (CROW-1207). A box that merely
    /// has `muse` on PATH never gets the token copy. Off-main + fire-and-forget:
    /// the write is global and self-heals.
    func syncMuseMCPBridge() {
        Task.detached(priority: .utility) {
            MuseMCPConfigWriter.bridgeJiraMCPDefault()
        }
    }

    /// Resolve a Manager's AI gateway from disk, or nil when unset/empty
    /// (CROW-402). `workspaceTag` is ``Session/managerWorkspaceTag``: a tagged
    /// extra Manager takes its workspace's gateway, or none when that
    /// workspace has none (CROW-1478) — see
    /// ``managerGatewayMatch(workspaceTag:config:)`` for the rule. Nil means
    /// the caller unsets `ANTHROPIC_*`.
    ///
    /// Every launch path funnels through here — fresh create, hydrate after a
    /// reboot (#1282), Recreate, and the extra-Manager handoff (#1315) all
    /// rebuild from the persisted `Session`, so the tag cannot be dropped by
    /// one of them.
    ///
    /// `sessionID` rides along as `X-Crow-Session` (CROW-1476), so the
    /// gateway's request log names the Manager.
    private func managerGatewayResolved(sessionID: UUID, workspaceTag: UUID?) -> GatewayResolver.Resolved? {
        guard let devRoot = ConfigStore.loadDevRoot(),
              let config = ConfigStore.loadConfig(devRoot: devRoot)
        else { return nil }
        let match = Self.managerGatewayMatch(workspaceTag: workspaceTag, config: config)
        if let workspaceTag {
            logManagerGatewayDecision(workspaceTag: workspaceTag, match: match)
        }
        guard let gateway = match.gateway, !gateway.isEmpty else { return nil }
        return GatewayResolver.resolve(gateway, crowSession: sessionID)
    }

    /// One line per tagged-Manager launch naming which gateway it got
    /// (CROW-1382), the Manager counterpart of `logGatewayLaunchDecision`.
    /// It names the outcome, never the Manager gateway: a tagged Manager
    /// doesn't use it (CROW-1478). Header names only — values are credentials.
    private func logManagerGatewayDecision(workspaceTag: UUID, match: SessionService.GatewayMatch) {
        let prefix = "[SessionService] Manager gateway for workspace tag \(workspaceTag)"
        guard let name = match.workspaceName else {
            CrowLog.info("\(prefix): workspace no longer exists; ANTHROPIC_* will be unset")
            return
        }
        guard let gateway = match.gateway, !gateway.isEmpty else {
            CrowLog.info("\(prefix): workspace '\(name)' has no gateway; ANTHROPIC_* will be unset")
            return
        }
        let names = gateway.customHeaders.keys.sorted().joined(separator: ", ")
        CrowLog.info("\(prefix): workspace '\(name)' -> \(gateway.baseURL), headers: \(names)")
    }

    /// A Manager's gateway as a ``SessionService.GatewayMatch``, for read paths
    /// that report a session's gateway uniformly (CROW-969).
    ///
    /// A Manager session has no worktree and no PR links, so `gatewayMatch` can
    /// never claim one — without this arm, `crow get-session` would report
    /// "no gateway" for a Manager that has one, recreating the exact blind spot
    /// CROW-969 exists to close. Cheap for the same reason as
    /// ``workspaceGatewayMatch(for:)``: config read only, no `op read`.
    public func managerGatewayMatch(for session: Session) -> SessionService.GatewayMatch? {
        guard let devRoot = ConfigStore.loadDevRoot(),
              let config = ConfigStore.loadConfig(devRoot: devRoot)
        else { return nil }
        return Self.managerGatewayMatch(workspaceTag: session.managerWorkspaceTag, config: config)
    }

    /// The Manager gateway rule (CROW-1382, CROW-1478), pure so it is
    /// unit-testable:
    ///
    /// ```
    /// untagged: resolved = config.managerGateway
    /// tagged:   resolved = workspace(id: tag)?.gateway   // never managerGateway
    /// ```
    ///
    /// A tagged Manager reports ``SessionService/GatewayMatchSource/workspace``
    /// and its tag as the workspace id — the tag is what `get-session` is asked
    /// about. It takes its workspace's gateway, or **none** when that workspace
    /// has none or an empty one, exactly like a work session in that
    /// workspace. A workspace without a gateway is how an operator keeps its
    /// traffic out of every Corveil org, so borrowing the Manager gateway's org
    /// key there would route it somewhere they never chose (CROW-1478).
    ///
    /// A tag whose workspace was removed fails closed the same way, with a nil
    /// `workspaceName`: Crow can't know whether the operator wanted that
    /// traffic in the Manager gateway's org. The primary Manager and untagged
    /// extras from before CROW-1386 keep `managerGateway`.
    public nonisolated static func managerGatewayMatch(
        workspaceTag: UUID?, config: AppConfig
    ) -> SessionService.GatewayMatch {
        guard let workspaceTag else {
            return SessionService.GatewayMatch(managerGateway: config.managerGateway)
        }
        guard let workspace = config.workspaces.first(where: { $0.id == workspaceTag }) else {
            return SessionService.GatewayMatch(removedManagerWorkspaceTag: workspaceTag)
        }
        return SessionService.GatewayMatch(taggedManagerWorkspace: workspace)
    }

    /// Resolve the AI gateway for a non-Manager session (CROW-402, CROW-891).
    ///
    /// Delegates the "which workspace claims this session" question to
    /// ``workspaceGatewayMatch(for:)`` — see there for the two-lookup rule — then
    /// resolves that workspace's gateway and logs the decision.
    ///
    /// Returns nil when nothing claims the session, or when the workspace that
    /// does has no gateway. Deliberate and logged, not an oversight: the callers
    /// then **unset** `ANTHROPIC_*` so a global `~/.zshrc` export (or a sibling
    /// workspace's gateway) can't bleed into a session Crow has no gateway for.
    /// There is no `managerGateway` fallback — the Manager's gateway is the
    /// Manager's alone.
    ///
    /// The resolved headers end with `X-Crow-Session: <sessionID>` (CROW-1476),
    /// so the gateway's request log names this session.
    ///
    /// ⚠️ Calls ``GatewayResolver/resolve(_:crowVersion:crowSession:resolveSecret:)``, which shells out to
    /// `op read` with a **15-second timeout per header**. This is a launch-path
    /// method only. A read RPC wanting the same information must call
    /// ``workspaceGatewayMatch(for:)`` instead, which touches no subprocess.
    func workspaceGatewayResolved(for sessionID: UUID) -> GatewayResolver.Resolved? {
        let match = workspaceGatewayMatch(for: sessionID)
        logGatewayLaunchDecision(sessionID: sessionID, match: match)
        guard let gateway = match?.gateway, !gateway.isEmpty else { return nil }
        return GatewayResolver.resolve(gateway, crowSession: sessionID)
    }

    /// One line per Claude launch/handoff naming where the session's gateway came
    /// from, so a rejection at the gateway can be traced to a workspace instead of
    /// guessed at (CROW-969). Before this, a bad gateway surfaced only as a bare
    /// "API error" with nothing pointing at the gateway, the workspace, or the
    /// header.
    ///
    /// Header **names** only — a value is a credential, and this line goes to
    /// stderr and the unified log. Headers whose `op://` reference fails to
    /// resolve are not re-reported here; `GatewayResolver` already names each one
    /// it drops. Clean division: this line says *which gateway*, that one says
    /// *which header failed*.
    private func logGatewayLaunchDecision(sessionID: UUID, match: SessionService.GatewayMatch?) {
        let prefix = "[SessionService] Gateway for session \(sessionID)"
        guard let match else {
            // Also covers an unreadable devRoot/config. Two distinct lines, because
            // "no workspace claims this repo" and "this session has no PR link to
            // claim by" need different fixes.
            if let slug = Self.repoSlug(fromPRLinks: appState.links(for: sessionID)) {
                CrowLog.info(
                    "\(prefix): No workspace claims repo \(slug); ANTHROPIC_* will be unset")
            } else {
                CrowLog.info(
                    "\(prefix): no workspace claims this session; ANTHROPIC_* will be unset")
            }
            return
        }
        let via = "workspace '\(match.workspaceName ?? "—")' (matched by \(match.source.rawValue))"
        guard let gateway = match.gateway, !gateway.isEmpty else {
            CrowLog.info("\(prefix): \(via) has no gateway; ANTHROPIC_* will be unset")
            return
        }
        let names = gateway.customHeaders.keys.sorted().joined(separator: ", ")
        CrowLog.info("\(prefix): \(via) -> \(gateway.baseURL), headers: \(names)")
    }

    /// Which workspace claims a session, against live config — the cheap half of
    /// ``workspaceGatewayResolved(for:)``.
    ///
    /// Cheap by construction: two small file reads plus a JSON decode, then pure
    /// string work. **No subprocess**, unlike `workspaceGatewayResolved`, so this
    /// is the one safe to call from a read RPC on the MainActor.
    public func workspaceGatewayMatch(for sessionID: UUID) -> SessionService.GatewayMatch? {
        guard let devRoot = ConfigStore.loadDevRoot(),
              let config = ConfigStore.loadConfig(devRoot: devRoot)
        else { return nil }
        return Self.gatewayMatch(
            worktreePath: appState.primaryWorktree(for: sessionID)?.worktreePath,
            prLinks: appState.links(for: sessionID),
            devRoot: devRoot,
            config: config)
    }

    /// Decide which workspace claims a session, from inputs the caller has already
    /// gathered. Two lookups, in order:
    ///
    /// 1. **Path** — `.work`/`.job` worktrees live at `{devRoot}/{workspace}/…`,
    ///    so the first component under devRoot names the workspace. Fast, and the
    ///    only lookup that can tell apart two workspaces sharing a repo.
    /// 2. **Repo slug** — a `.review` clone lives at `{devRoot}/crow-reviews/…`,
    ///    so path math yields the literal `"crow-reviews"` and matches nothing.
    ///    That silently unset the gateway for *every* review (CROW-891). Fall back
    ///    to the PR link's `owner/repo` and ask which workspace claims it.
    ///
    /// Because the two lookups can land on *different* workspaces for the same
    /// repo, a work session and a review of that repo's PR may resolve to
    /// different gateways — which is exactly the divergence CROW-969 found, and
    /// why ``SessionService.GatewayMatch/source`` is reported rather than discarded.
    ///
    /// The match carries its workspace's `gateway` even when that is nil, so
    /// callers can tell "no workspace claimed this session" from "a workspace
    /// claimed it and has no gateway" — two states with identical behavior but
    /// different fixes.
    ///
    /// Pure — no `ConfigStore`, no actor state — so the whole rule is directly
    /// unit-testable, which the resolver it was extracted from never was
    /// (ADR 0012). Logs nothing: `get-session` calls this on every read, and a
    /// resolution decision is a *launch*-time event.
    public nonisolated static func gatewayMatch(
        worktreePath: String?,
        prLinks: [SessionLink],
        devRoot: String,
        config: AppConfig
    ) -> SessionService.GatewayMatch? {
        // 1. Path fast path. Case-insensitive: APFS is case-preserving but
        // case-insensitive, so an on-disk folder can differ in case from the
        // configured workspace name and still be the same directory.
        //
        // Reserved dev-root directories are skipped rather than looked up. A
        // review clone's first path component is `crow-reviews`, so a workspace
        // that had taken that name would match here and bind *every* review to
        // itself, shadowing the slug fallback below. `validateName` now rejects
        // the name, but a config written before that still has to resolve
        // correctly.
        if let worktreePath,
           let wsName = workspaceName(forWorktreePath: worktreePath, devRoot: devRoot),
           !DevRootLayout.isReservedWorkspaceName(wsName),
           let workspace = config.workspaces.first(where: { $0.name.lowercased() == wsName.lowercased() }) {
            return SessionService.GatewayMatch(workspace: workspace, source: .worktreePath)
        }

        // 2. Repo-slug fallback — reviews, and any session whose worktree isn't
        // under a configured workspace folder. Gated on the precondition rather
        // than `session.kind == .review` because work sessions also carry `.pr`
        // links once their PR opens, and one whose path lookup failed should
        // inherit its repo's workspace gateway too.
        if let slug = repoSlug(fromPRLinks: prLinks),
           let workspace = config.workspace(forRepoSlug: slug) {
            return SessionService.GatewayMatch(workspace: workspace, source: .repoSlug)
        }

        return nil
    }

    /// First parseable `owner/repo` slug among a session's PR links, or nil.
    ///
    /// Uses the same `Session.parseReviewPR` that `createReviewSession` used to
    /// build the clone directory, so gateway resolution can never disagree with
    /// what creation decided the repo was. Extracted as a pure function so the
    /// link-selection rule is unit-testable without standing up the terminal
    /// machinery (same reasoning as `shouldStripCursorReviewClone`).
    ///
    /// GitLab MR URLs don't fit `parseReviewPR`'s shape and yield a slug that
    /// claims nothing — which lands on "unset", exactly today's behavior. The
    /// mis-parse is upstream of here (clone naming uses the same parser).
    nonisolated static func repoSlug(fromPRLinks links: [SessionLink]) -> String? {
        for link in links where link.linkType == .pr {
            if let parsed = Session.parseReviewPR(url: link.url) {
                return "\(parsed.owner)/\(parsed.repo)"
            }
        }
        return nil
    }

    /// Derive the workspace folder name from a worktree path:
    /// `{devRoot}/{workspace}/{repo-folder}` → `{workspace}`. Pure path math, so
    /// `nonisolated` — it touches no instance state and is unit-testable without
    /// hopping to the main actor.
    ///
    /// Public because this string *is* the link between a session and its
    /// workspace — there is no id on either side — so `workspace-edit` and
    /// `workspace-remove` need it to count what a rename or removal would orphan
    /// (CROW-809).
    ///
    /// Review clones live at `{devRoot}/crow-reviews/{repo}-pr-{N}`, so this
    /// returns the literal `"crow-reviews"` for them — never a workspace name.
    /// That's what `workspaceGatewayResolved`'s slug fallback exists for
    /// (CROW-891).
    public nonisolated static func workspaceName(forWorktreePath path: String, devRoot: String) -> String? {
        let root = (devRoot as NSString).standardizingPath
        let full = (path as NSString).standardizingPath
        guard full.hasPrefix(root + "/") else { return nil }
        let relative = String(full.dropFirst(root.count + 1))
        return relative.split(separator: "/").first.map(String.init)
    }

    /// Legacy entry point preserved for tests that don't have a `Session` in
    /// hand. Builds a Claude-style command keyed only on `sessionName` and
    /// the live remote-control / auto-permission state. New call sites
    /// should use `managerCommand(for:)` instead so the agent is honored.
    /// The permission mode a Manager's terminal launch resumes in: the one
    /// its conversation ran in on the SDK runtime, once it moved between
    /// runtimes (`resumeByID`). Nil otherwise: the Manager auto setting.
    static func resumedPermissionMode(_ session: Session) -> String? {
        session.resumeByID ? session.agentPermissionMode : nil
    }

    func managerCommand(sessionName: String) -> String {
        let stub = Session(name: sessionName, kind: .manager, agentKind: .claudeCode)
        return managerCommand(for: stub)
    }

    /// Create the single agent terminal for a Manager session and persist
    /// it. Routes through the same backend-selection path as work sessions
    /// (#314): on tmux this registers a window and pastes the agent command
    /// into it via the shared xterm.js cockpit surface.
    /// `trackReadiness: false` matches the Manager's command-launches-agent
    /// model — no readiness/launchClaude flow. Explore (CROW-1237) is the
    /// exception: an `initialPrompt` is deferred like a job (`#408`) so the
    /// brief is argv once the shell is live, not a composer paste race.
    @discardableResult
    func createManagerTerminal(
        session: Session, cwd: String, initialPrompt: String? = nil,
        preserving existing: [SessionTerminal] = [],
        promptPath: String? = nil
    ) -> SessionTerminal {
        let command = managerCommand(for: session, cwd: cwd)
        // The Manager agent is the terminal's command, so creating the
        // terminal is the launch: `agent_state` reads `starting` until its
        // first hook (CROW-1475). Covers create-manager, restart and handoff.
        appState.noteAgentLaunch(sessionID: session.id)
        // CROW-539: install hook config so `crow hook-event` fires for the
        // Manager, driving the same activity indicators worker cards get. The
        // Manager has no worktree and runs at the dev root, so hooks carry the
        // explicit `--session <managerID>` (writeHookConfig bakes it in) — the
        // cwd-fallback resolver can't route to the Manager. Written before the
        // gateway-env block below so writeGatewayEnv's 0o600 re-apply (the env
        // can carry a bearer token) is the final write; both merge into the same
        // {devRoot}/.claude/settings.local.json without clobbering each other.
        writeManagerHookConfig(for: session, dirPath: cwd)
        // CROW-600: a brand-new devRoot would otherwise block the Manager on the
        // agent's trust gate. No-ops when already trusted (#830 Codex, #861 Grok).
        // ⚠️ Grok's folder trust cascades to subdirectories, so seeding the devRoot
        // makes every review clone under `{devRoot}` Grok-trusted — the review-clone
        // strip is therefore the *only* guard between that cascade and committed-hook
        // RCE, so every path that opens Grok in a review clone MUST strip before it
        // opens. That invariant now lives in ONE place: every launch path routes
        // through `prepareWorktreeForAgentLaunch` (grep its call sites), so a new
        // path can't forget the strip (#861 review r8/r17). Manager sessions are
        // never `.review`, so here the shared helper only seeds (the strip no-ops).
        SessionService.prepareWorktreeForAgentLaunch(
            agentKind: session.agentKind, sessionKind: session.kind, sessionID: session.id,
            worktreePath: cwd,
            ownership: SessionService.HookOwnership.snapshot(
                appState, crowPath: owner.managerCrowBinary()))
        // CROW-402: write the Manager gateway env block to {devRoot}/.claude so
        // manual `claude` re-runs in this terminal inherit the same routing. The
        // Manager's cwd is the devRoot. #861 review r17/r18 (Yellow 2): the env can
        // carry an `Authorization: Bearer`, and a Grok/Codex Manager compat-loads
        // `.claude/settings.local.json` in a devRoot the seed above just trusted —
        // so write the bearer only for a Claude Manager, and for a compat-loading
        // Manager actively CLEAR it (`resolved: nil`) so a prior Claude Manager's
        // token can't linger in a now-trusted devRoot. A Cursor/OpenCode/Antigravity
        // Manager never reads the file, so it's left untouched (no rewrite churn).
        writeManagerGatewayEnv(
            managerKind: session.agentKind, dirPath: cwd, sessionID: session.id,
            workspaceTag: session.managerWorkspaceTag)

        // Persist the bare Manager command so recreate/hydrate still launches
        // the TUI. The explore brief is a one-shot pending launch (#408) —
        // stuffing it into `SessionTerminal.command` would re-fire on Recreate.
        let seedCommand = Self.exploreSeedLaunchCommand(
            session: session, baseCommand: command, prompt: initialPrompt,
            promptPath: promptPath)
        let rawTerminal = SessionTerminal(
            sessionID: session.id,
            name: session.name,
            cwd: cwd,
            command: command
        )
        let deferSeed = seedCommand != nil
        if let seedCommand {
            // Seed readiness + pending-launch BEFORE register so a sentinel
            // that fires on a later main-actor turn always finds them (#408).
            appState.terminalReadiness[rawTerminal.id] = .uninitialized
            appState.pendingLaunchCommands[rawTerminal.id] = seedCommand
            appState.autoLaunchTerminals.insert(rawTerminal.id)
        }
        // Register the row as persisted, `command` included, and skip only the
        // paste: the seeded launch runs from `pendingLaunchCommands`. A
        // command-less copy would classify as a plain shell and leave the
        // window without `alternate-screen` (CROW-1404).
        let terminal = owner.prepareTerminal(
            rawTerminal, trackReadiness: deferSeed, pasteCommand: !deferSeed)

        // `preserving` carries command-less Shell tabs to keep across an
        // extra-Manager handoff (CROW-1283 / CROW-1297); it is empty on the
        // ensure/create path, so that behavior is unchanged. Persist by
        // terminal id (not "any terminal for this session") so the new agent
        // terminal is appended even when preserved Shell rows for the same
        // session are already on disk. The new row stays `isManaged: false`.
        appState.terminals[session.id] = existing + [terminal]

        store.mutate { data in
            if !data.terminals.contains(where: { $0.id == terminal.id }) {
                data.terminals.append(terminal)
            }
        }

        if Self.managerCommandCarriesRemoteControl(command) {
            // See hydrate path: gate on what the agent actually emitted, not
            // on the global toggle, so a Cursor Manager doesn't get a stale
            // RC badge or a `/rename` injection (CROW-433 review).
            appState.remoteControlActiveTerminals.insert(terminal.id)
        }
        return terminal
    }

    /// Whether a built Manager command launches the agent with a native
    /// Remote Control flag. That decides the RC badge and Claude's `/rename`
    /// injection, so it reads what the agent emitted, not the global toggle
    /// (CROW-433). There are two spellings. Claude's `--rc` (`ClaudeLaunchArgs`)
    /// and Antigravity's session-scoped `--remote-control` (CROW-1428,
    /// `AntigravityLaunchArgs.remoteControlFlag`). The Antigravity flag sits
    /// inside a shell-time ADC guard, so the badge also lights on an ADC
    /// sign-in where the guard drops it (documented in the harness matrix).
    /// Antigravity has no `/rename`, so the badge is all that over-claims.
    nonisolated static func managerCommandCarriesRemoteControl(_ command: String) -> Bool {
        command.contains(" --rc")
            || command.contains(" \(AntigravityLaunchArgs.remoteControlFlag)")
    }

    /// Write the explore brief and wrap `baseCommand` so the agent starts
    /// with it as argv. Nil when there is no prompt or the write failed —
    /// the launch is then unseeded; the brief is never pasted (CROW-1327).
    nonisolated static func exploreSeedLaunchCommand(
        session: Session, baseCommand: String, prompt: String?,
        promptPath: String? = nil
    ) -> String? {
        guard let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        // Handoff passes its own file so it does not clobber the Explore seed
        // (CROW-1314). Explore / ticket launch keeps the original path.
        let path = promptPath ?? TodoRPC.explorePromptPath(sessionID: session.id)
        guard TodoRPC.writeBriefFile(prompt, to: path) else {
            CrowLog.info("[Manager] failed to write explore prompt \(path)")
            return nil
        }
        return TodoRPC.seedLaunchCommand(
            baseCommand: baseCommand, promptPath: path, agentKind: session.agentKind)
    }

    /// Create an additional (non-primary) Manager session in `cwd`. Returns the
    /// new session's id. The terminal is set up by `createManagerTerminal`.
    ///
    /// `agentKind` is an optional one-shot override from the "+" picker menu
    /// (#582): when supplied it wins over the configured default for this
    /// session only, without mutating `agentsByKind` / `defaultAgentKind`.
    /// `nil` falls back to the configured Manager agent.
    ///
    /// `initialPrompt` (Explore, CROW-1237) is fed as argv on first launch
    /// the way jobs feed `.crow-job-prompt.md` — not pasted into the composer.
    ///
    /// `workspaceID` tags the Manager with a workspace (CROW-1382) — callers
    /// resolve and validate it first (`ManagerWorkspaceTag.resolve`). It is
    /// written once here and never changed: the gateway, the transcript
    /// opt-in and the starting brief all key off it. A tagged Manager's first
    /// launch is seeded with ``ManagerWorkspaceBrief``, ahead of any
    /// `initialPrompt`. An id that names no workspace is dropped rather than
    /// persisted, so a stale tag can't be created.
    ///
    /// `runtime` is an explicit `--runtime` the caller already validated
    /// (`SDKRuntimeSettings.newSessionRuntime`); nil takes
    /// `sdkRuntime.byKind.manager`. An SDK Manager gets no terminal: its
    /// runner starts and takes `initialPrompt` as its first message
    /// (crow#1634); ``SessionService/awaitManagerLaunch(sessionID:)`` waits
    /// for that.
    @discardableResult
    public func createManagerSession(
        name: String, cwd: String, agentKind override: AgentKind? = nil,
        initialPrompt: String? = nil, workspaceID: UUID? = nil, runtime requested: AgentRuntime? = nil
    ) -> UUID {
        let agentKind = resolvedManagerAgentKind(override)
        let runtime = newManagerRuntime(agentKind: agentKind, requested: requested)
        // The live pointer in production; a temp tree in tests (ADR 0012).
        let devRoot = owner.managerDevRoot()
        let workspace = workspaceID.flatMap { id in
            devRoot.flatMap { ConfigStore.loadConfig(devRoot: $0) }?
                .workspaces.first(where: { $0.id == id })
        }
        var session = Session(
            name: name, status: .active, kind: .manager, agentKind: agentKind,
            agentRuntime: runtime, workspaceID: workspace?.id)
        // Every later terminal launch of an SDK Manager resumes by id.
        if runtime == .sdk { session.resumeByID = true }
        let prompt = workspace.map {
            ManagerWorkspaceBrief.prompt(workspace: $0, devRoot: devRoot, followUp: initialPrompt)
        } ?? initialPrompt
        let isolated = ManagerIdentity.resolvedCwd(
            requested: cwd, sessionID: session.id, isPrimary: false, devRoot: devRoot)
        if isolated != cwd, let root = devRoot {
            ManagerIdentity.prepareDirectory(at: isolated, orchestrationRoot: root)
        }
        // Append, so a new extra Manager is last in store order and therefore
        // last among the sidebar's extra-Manager rows until `reorder-manager`
        // moves it (CROW-1294). The primary is the well-known id; array
        // position does not choose the nav pill.
        appState.sessions.append(session)
        store.mutate { $0.sessions.append(session) }
        if runtime == .sdk {
            launchSDKManager(session.id, brief: prompt)
        } else {
            createManagerTerminal(session: session, cwd: isolated, initialPrompt: prompt)
        }
        return session.id
    }

    /// Which terminals an extra-Manager handoff replaces (CROW-1297).
    ///
    /// Work-session handoff destroys `isManaged` rows and keeps Shell tabs.
    /// A Manager agent pane is deliberately not managed: `isManaged` means
    /// "relaunch as a shell, then paste `claude --continue`" (#31), and
    /// `createManagerTerminal` leaves the flag false so hydrate keeps
    /// launching the agent as the window's shell command. The pane to
    /// replace is the one ``SessionTerminal/isAgentSurface(session:)``
    /// already names — a Manager terminal whose `command` is set.
    /// Command-less Shell tabs are not agent surfaces and survive.
    nonisolated static func extraManagerHandoffSplit(
        terminals: [SessionTerminal], session: Session
    ) -> (replace: [SessionTerminal], keep: [SessionTerminal]) {
        var replace: [SessionTerminal] = []
        var keep: [SessionTerminal] = []
        replace.reserveCapacity(terminals.count)
        for terminal in terminals {
            if terminal.isAgentSurface(session: session) {
                replace.append(terminal)
            } else {
                keep.append(terminal)
            }
        }
        return (replace, keep)
    }

    /// Hand an **extra** Manager (CROW-1283) off to a different coding agent
    /// mid-flight. The primary Manager is refused upstream in
    /// `AgentHandoffController.handoffAgent` (it reconciles via Settings +
    /// `restartManager`); this only ever runs for a `kind == .manager` session
    /// whose id is not `AppState.managerSessionID`.
    ///
    /// Unlike the worktree handoff, there is no git worktree: the incoming agent
    /// launches in the identity directory the session already runs in
    /// (`.crow/managers/<uuid>/`, #1282 / ADR 0028), seeded with a short resume
    /// brief instead of the `git status` worktree brief. Hook + gateway config
    /// are written into that identity directory by `createManagerTerminal`, the
    /// same way the current agent's launch does. The resume brief is a context
    /// pointer (CROW-1314 / ADR 0011): the prior `harnessConversationID` and a
    /// `capture-pane` tail are read **before** `applyAgentKind` clears the id
    /// and **before** the old pane is destroyed. The brief is written to its
    /// own temp file, not the Explore seed. Persisting the new `agentKind`
    /// still drops `harnessConversationID`, so a later cold start resumes the
    /// NEW agent's conversation, never the previous harness's id.
    @MainActor
    @discardableResult
    func handoffExtraManager(
        sessionID: UUID, to targetKind: AgentKind, priorKind: AgentKind, note: String?
    ) async throws -> UUID {
        // An SDK Manager (crow#1634) has no pane to read: its recent
        // conversation comes from the event store (#1619), read before its
        // runner stops. Then it leaves the SDK, and the handoff opens the new
        // agent's terminal as for any Manager.
        var conversation: String?
        if usesSDK(sessionID) {
            conversation = await owner.agentRecords?.recentConversation(
                session: sessionID, itemLimit: AgentHandoff.conversationMaxItems)
            try await owner.runtimeSwitch.leaveSDKForHandoff(sessionID: sessionID)
        }
        guard let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }) else {
            throw AgentHandoffError.sessionNotFound
        }
        var session = appState.sessions[idx]

        // The identity directory the session already has — the agent pane's
        // cwd is the source of truth. A Manager agent pane is `isManaged:
        // false` on purpose (ADR 0013), so keying this on `isManaged` always
        // missed it and fell through to the dev root. Fall back to the dev
        // root so a Manager whose terminal was reaped still resolves one.
        // `resolvedCwd` relocates a devRoot-based extra Manager into its
        // isolated identity dir; an already-isolated cwd is returned unchanged.
        let devRoot = ConfigStore.loadDevRoot()
        let existing = appState.terminals(for: sessionID)
        let agentPane = existing.first(where: { $0.isAgentSurface(session: session) })
        guard let requestedCwd = agentPane?.cwd ?? devRoot else {
            throw AgentHandoffError.noWorktree
        }
        let cwd = ManagerIdentity.resolvedCwd(
            requested: requestedCwd, sessionID: sessionID, isPrimary: false, devRoot: devRoot)
        // Ensure the identity dir exists with its CLAUDE.md / AGENTS.md links
        // (idempotent) whenever we land in one — a relocated or reaped Manager
        // may not have it yet.
        if let root = devRoot,
           cwd == ManagerIdentity.directory(devRoot: root, sessionID: sessionID) {
            ManagerIdentity.prepareDirectory(at: cwd, orchestrationRoot: root)
        }

        // Capture the prior conversation and the live pane BEFORE
        // `applyAgentKind` clears `harnessConversationID` and BEFORE
        // `TerminalRouter.destroy` tears the pane down (CROW-1314).
        let sessionLinks = appState.links[sessionID] ?? []
        let scrollback = agentPane.flatMap {
            TerminalRouter.captureScrollback($0, linesBack: AgentHandoff.scrollbackMaxLines)
        }
        let context = ManagerHandoffContext(
            sessionName: session.name,
            ticketURL: session.effectiveTicketURL(from: sessionLinks),
            ticketTitle: session.ticketTitle,
            links: sessionLinks.map {
                ManagerHandoffLink(label: $0.label, url: $0.url, type: $0.linkType.rawValue)
            },
            scratch: AgentHandoff.originatingScratch(in: store.data.todos, sessionID: sessionID),
            transcriptPath: HarnessTranscriptLocator.path(
                kind: priorKind,
                conversationID: session.harnessConversationID,
                cwd: agentPane?.cwd ?? cwd),
            scrollback: scrollback,
            recentConversation: conversation
        )
        let brief = AgentHandoff.buildManagerPrompt(
            from: priorKind, to: targetKind, note: note, devRoot: devRoot, context: context)

        // Persist the new agent (drops the prior harness conversation id via
        // `applyAgentKind`). Mirrors the worktree handoff's persist block.
        _ = session.applyAgentKind(targetKind)
        session.updatedAt = Date()
        appState.sessions[idx] = session
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == sessionID }) {
                data.sessions[i].agentKind = session.agentKind
                data.sessions[i].harnessConversationID = session.harnessConversationID
                data.sessions[i].updatedAt = session.updatedAt
            }
        }

        // Replace the agent pane. Work sessions key this on `isManaged` so
        // Shell tabs survive; a Manager agent pane is `isManaged: false` on
        // purpose, so that filter left the old agent running and appended a
        // second window (CROW-1297). `isAgentSurface` is the existing test
        // for "this Manager terminal is the agent pane": `command` is set.
        // Command-less Shell tabs stay. Do not set `isManaged` on the
        // replacement — that flag is the work-session relaunch path
        // (shell, then `claude --continue`).
        let (agentPanes, shells) = Self.extraManagerHandoffSplit(
            terminals: existing, session: session)
        for terminal in agentPanes {
            appState.terminalReadiness.removeValue(forKey: terminal.id)
            appState.autoLaunchTerminals.remove(terminal.id)
            appState.pendingLaunchCommands.removeValue(forKey: terminal.id)
            appState.remoteControlActiveTerminals.remove(terminal.id)
            TerminalRouter.destroy(terminal)
        }
        let replacingIDs = Set(agentPanes.map(\.id))
        store.mutate { data in
            data.terminals.removeAll { replacingIDs.contains($0.id) }
        }
        // The old agent process is gone; drop its SessionStart so the new
        // agent's readiness is observed fresh (parity with `restartManager`).
        appState.resetHookStateForAgentRelaunch(sessionID: sessionID)

        // Recreate the Manager agent terminal in the identity dir, seeded with
        // the resume brief as argv (deferred like Explore/#408). This also
        // writes the new agent's hook + gateway config into `cwd` and syncs its
        // MCP bridge (via `writeManagerHookConfig`).
        let prepared = createManagerTerminal(
            session: session, cwd: cwd, initialPrompt: brief, preserving: shells,
            promptPath: TodoRPC.handoffPromptPath(sessionID: session.id))
        appState.activeTerminalID[sessionID] = prepared.id

        CrowLog.info("[CrowTelemetry agent:handoff] session=\(sessionID.uuidString) manager=true from=\(priorKind.rawValue) to=\(targetKind.rawValue) terminal=\(prepared.id.uuidString)")
        return prepared.id
    }

    /// Resolve the agent for a new Manager session: an explicit per-session
    /// choice wins **when an agent is registered for it**, otherwise the
    /// configured default (`agentsByKind["manager"] ?? defaultAgentKind`).
    /// Never mutates config.
    ///
    /// The single choke point both `create-manager` surfaces funnel through —
    /// the web RPC and the daemon RPC (`createManagerSession` directly). Routing the registry
    /// gate here (CROW-593; #834, via `AgentRegistry.registeredKind`) keeps the
    /// two symmetric — neither can persist a Manager with an unregistered kind
    /// that `managerCommand` would then silently launch as the default.
    func resolvedManagerAgentKind(_ explicit: AgentKind?) -> AgentKind {
        AgentRegistry.shared.registeredKind(explicit) ?? appState.agentKind(for: .manager)
    }
}

// MARK: - Gateway resolution reporting (CROW-969)

extension SessionService {
    /// Which lookup claimed a session's gateway.
    ///
    /// Raw values are the strings `crow get-session` reports as
    /// `workspace_match`, so they are API — renaming one breaks scripts.
    public enum GatewayMatchSource: String, Sendable {
        /// `{devRoot}/{workspace}/…` path math — work and job sessions.
        case worktreePath = "worktree_path"
        /// The PR link's `owner/repo`, matched against a workspace's
        /// `alwaysInclude`/`autoReviewRepos` — the CROW-891 review-clone path.
        case repoSlug = "repo_slug"
        /// The Manager's own gateway, which belongs to no workspace. Produced
        /// only by ``SessionService/managerGatewayMatch(for:)``, never by the pure
        /// ``SessionService/gatewayMatch(worktreePath:prLinks:devRoot:config:)``,
        /// so it can't leak into the workspace launch log.
        case manager
        /// An extra Manager tagged with a workspace at creation (CROW-1382).
        /// Like ``manager``, produced only by the Manager match path.
        case workspace
    }

    /// Which workspace claims a session, and how.
    ///
    /// Carries the claimed workspace's `gateway` — **possibly nil** — so callers
    /// can tell "no workspace claimed this session" from "a workspace claimed it
    /// and has no gateway". Those two states produce identical behavior
    /// (`ANTHROPIC_*` unset) but need different fixes, and collapsing them is part
    /// of why CROW-969 took so long to diagnose.
    public struct GatewayMatch: Sendable {
        /// Nil for ``GatewayMatchSource/manager`` — the Manager gateway is not a
        /// workspace's.
        public var workspaceID: UUID?
        /// Nil for ``GatewayMatchSource/manager``, and for a tagged Manager
        /// whose workspace was removed.
        public var workspaceName: String?
        public var source: GatewayMatchSource
        public var gateway: WorkspaceGateway?

        init(workspace: WorkspaceInfo, source: GatewayMatchSource) {
            self.workspaceID = workspace.id
            self.workspaceName = workspace.name
            self.source = source
            self.gateway = workspace.gateway
        }

        init(managerGateway: WorkspaceGateway?) {
            self.workspaceID = nil
            self.workspaceName = nil
            self.source = .manager
            self.gateway = managerGateway
        }

        /// A tagged Manager takes its workspace's own gateway or none — never
        /// `AppConfig.managerGateway` (CROW-1478). An empty gateway is
        /// reported as none, so `get-session` says `gateway_base_url: null`
        /// instead of a blank URL.
        init(taggedManagerWorkspace workspace: WorkspaceInfo) {
            self.workspaceID = workspace.id
            self.workspaceName = workspace.name
            self.source = .workspace
            if let own = workspace.gateway, !own.isEmpty {
                self.gateway = own
            } else {
                self.gateway = nil
            }
        }

        /// A tagged Manager whose workspace no longer exists: no gateway
        /// (fails closed, CROW-1478). Still reported as the workspace match,
        /// with the tag as its id and no name.
        init(removedManagerWorkspaceTag tag: UUID) {
            self.workspaceID = tag
            self.workspaceName = nil
            self.source = .workspace
            self.gateway = nil
        }
    }
}

// MARK: - SessionService facades (CROW-1113)

extension SessionService {
    public func ensureManagerSession(devRoot: String) { manager.ensureManagerSession(devRoot: devRoot) }
    @discardableResult
    public func reconcilePrimaryManagerCwd(devRoot: String, devRootConfigured: Bool) -> Bool {
        manager.reconcilePrimaryManagerCwd(devRoot: devRoot, devRootConfigured: devRootConfigured)
    }
    public func restartManager(devRoot: String) { manager.restartManager(devRoot: devRoot) }
    func armManagerExitMonitor() { manager.armManagerExitMonitor() }

    func managerCommand(for session: Session) -> String { manager.managerCommand(for: session) }
    func managerCommand(for session: Session, cwd: String?, devRoot: String? = nil) -> String {
        manager.managerCommand(for: session, cwd: cwd, devRoot: devRoot)
    }
    func managerCommand(sessionName: String) -> String { manager.managerCommand(sessionName: sessionName) }
    func writeManagerGatewayEnv(managerKind: AgentKind) { manager.writeManagerGatewayEnv(managerKind: managerKind) }
    func writeManagerGatewayEnv(
        managerKind: AgentKind, dirPath: String, sessionID: UUID, workspaceTag: UUID? = nil
    ) {
        manager.writeManagerGatewayEnv(
            managerKind: managerKind, dirPath: dirPath, sessionID: sessionID, workspaceTag: workspaceTag)
    }
    func writeManagerHookConfig(for session: Session, dirPath: String) {
        manager.writeManagerHookConfig(for: session, dirPath: dirPath)
    }
    func syncCursorMCPBridge() { manager.syncCursorMCPBridge() }
    func syncGrokMCPBridge() { manager.syncGrokMCPBridge() }
    func syncAntigravityMCPBridge() { manager.syncAntigravityMCPBridge() }
    func syncMuseMCPBridge() { manager.syncMuseMCPBridge() }
    func workspaceGatewayResolved(for sessionID: UUID) -> GatewayResolver.Resolved? {
        manager.workspaceGatewayResolved(for: sessionID)
    }

    public func managerGatewayMatch(for session: Session) -> GatewayMatch? {
        manager.managerGatewayMatch(for: session)
    }
    public func workspaceGatewayMatch(for sessionID: UUID) -> GatewayMatch? {
        manager.workspaceGatewayMatch(for: sessionID)
    }

    @discardableResult
    public func createManagerSession(
        name: String, cwd: String, agentKind override: AgentKind? = nil,
        initialPrompt: String? = nil, workspaceID: UUID? = nil, runtime: AgentRuntime? = nil
    ) -> UUID {
        manager.createManagerSession(
            name: name, cwd: cwd, agentKind: override, initialPrompt: initialPrompt,
            workspaceID: workspaceID, runtime: runtime)
    }
    func resolvedManagerAgentKind(_ explicit: AgentKind?) -> AgentKind {
        manager.resolvedManagerAgentKind(explicit)
    }

    /// Primary Manager Settings reconcile (CROW-433 / CROW-1281): extra Managers
    /// keep a one-shot picker override; the primary adopts `configuredKind`. When
    /// that kind actually changes, drop `harnessConversationID` so cold start
    /// cannot pass the previous harness's id to the new CLI.
    @discardableResult
    nonisolated static func reconcilePrimaryManagerAgentKind(
        _ session: inout Session, configuredKind: AgentKind
    ) -> Bool {
        guard session.id == AppState.managerSessionID else { return false }
        return session.applyAgentKind(configuredKind)
    }

    /// Decide which workspace claims a session (see `ManagerSessionController.gatewayMatch`).
    public nonisolated static func gatewayMatch(
        worktreePath: String?, prLinks: [SessionLink], devRoot: String, config: AppConfig
    ) -> GatewayMatch? {
        ManagerSessionController.gatewayMatch(
            worktreePath: worktreePath, prLinks: prLinks, devRoot: devRoot, config: config)
    }

    /// First `owner/repo` slug among a session's PR links (see `ManagerSessionController.repoSlug`).
    nonisolated static func repoSlug(fromPRLinks links: [SessionLink]) -> String? {
        ManagerSessionController.repoSlug(fromPRLinks: links)
    }

    /// Derive the workspace folder name from a worktree path (see `ManagerSessionController.workspaceName`).
    public nonisolated static func workspaceName(forWorktreePath path: String, devRoot: String) -> String? {
        ManagerSessionController.workspaceName(forWorktreePath: path, devRoot: devRoot)
    }
}
