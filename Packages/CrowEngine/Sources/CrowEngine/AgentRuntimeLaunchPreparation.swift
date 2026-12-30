import CrowClaude
import CrowCodex
import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

extension SessionService {
    /// Get a Claude session's worktree ready for its SDK runner (crow#1618),
    /// the way the terminal launch gets it ready for `claude`: the launch gate
    /// (`prepareWorktreeForAgentLaunch`), Crow's hooks in
    /// `.claude/settings.local.json`, and the workspace gateway's `env` block
    /// in the same file. The runner keeps hooks on, so `crow hook-event` fires
    /// for an SDK session exactly as for a terminal one, and Claude Code reads
    /// the gateway's headers from that file (they never enter the runner's
    /// environment, `AgentRuntimeEnvironment`).
    ///
    /// Returns the worktree path, or nil when the session has none. A
    /// Manager has no worktree: it gets the folder and the writes its
    /// terminal launch would (crow#1634).
    ///
    /// ⚠️ Resolves the gateway with `workspaceGatewayResolved`, which runs
    /// `op read` per header, as the terminal launch does. Launch path only.
    ///
    /// A review (crow#1635) gets the launch gate only. Its runner reads nothing
    /// from the clone, so Crow's hooks reach it as flag settings
    /// (``ReviewSDKLaunch``) and its gateway through its environment
    /// (``applyReviewRunnerGateway(_:sessionID:)``); writing either into the
    /// clone would only put the gateway key in the PR head's working tree.
    ///
    /// A Codex work session or job (crow#1872, crow#1875) gets what its
    /// terminal launch gets (``prepareCodexRuntimeLaunch(_:path:)``). Its
    /// gateway reaches the runner as a route in the start options and a key in
    /// its environment, never a file. A Codex review gets the launch gate only
    /// (crow#1875): its runner keeps the clone untrusted, so nothing Crow
    /// wrote there would load, and it gets no folder trust.
    ///
    /// An OpenCode session (crow#2037) gets the launch gate and loses Crow's
    /// terminal plugin (``prepareOpencodeRuntimeLaunch(_:path:)``). A Grok
    /// Build one (crow#2042) gets the launch gate, and loses Crow's terminal
    /// hooks and any gateway block (``prepareGrokRuntimeLaunch(_:path:)``). An
    /// Antigravity one (crow#2044) gets the launch gate and Crow's Jira MCP
    /// mirror, and loses Crow's terminal hooks
    /// (``prepareAntigravityRuntimeLaunch(_:path:)``).
    @discardableResult
    public func prepareAgentRuntimeLaunch(sessionID: UUID) -> String? {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else { return nil }
        if session.isManager { return prepareManagerRuntimeLaunch(session) }
        guard let worktree = appState.primaryWorktree(for: sessionID) else { return nil }
        let path = worktree.worktreePath
        if session.agentKind == .codex {
            prepareCodexRuntimeLaunch(session, path: path)
            return path
        }
        if session.agentKind == .openCode {
            prepareOpencodeRuntimeLaunch(session, path: path)
            return path
        }
        if session.agentKind == .grok {
            prepareGrokRuntimeLaunch(session, path: path)
            return path
        }
        if session.agentKind == .antigravity {
            prepareAntigravityRuntimeLaunch(session, path: path)
            return path
        }
        let crowPath = ClaudeHookConfigWriter.resolveCrowBinary(devRoot: ConfigStore.loadDevRoot())
        AgentLaunchController.prepareWorktreeForAgentLaunch(
            agentKind: .claudeCode, sessionKind: session.kind, sessionID: sessionID,
            worktreePath: path,
            ownership: AgentLaunchController.HookOwnership.snapshot(appState, crowPath: crowPath))
        if session.kind == .review { return path }
        if let crowPath, let agent = AgentRegistry.shared.agent(for: .claudeCode) {
            do {
                try agent.hookConfigWriter.writeHookConfig(worktreePath: path, sessionID: sessionID, crowPath: crowPath)
            } catch {
                CrowLog.info("[AgentRuntime] Failed to write hook config for session \(sessionID.uuidString): \(error.localizedDescription)")
            }
        }
        ClaudeHookConfigWriter.writeGatewayEnv(
            dirPath: path, resolved: workspaceGatewayResolved(for: sessionID),
            toolEnvScriptPath: toolEnvScriptPath)
        return path
    }

    /// An SDK Codex session's worktree, made ready the way the terminal
    /// launch makes it ready for `codex` (crow#1872):
    ///
    /// - the launch gate, with Codex's folder trust and the per-hook trust of
    ///   Crow's hooks (`CodexTrustSeeder`, CROW-1381);
    /// - Crow's hooks in the worktree's `.codex/hooks.json`;
    /// - no gateway `env` block in `.claude/settings.local.json`, which Codex
    ///   compat-loads: one a Claude launch left is cleared, as the terminal
    ///   launch of a compat-loading harness clears it (#861);
    /// - `AGENTS.md` and the MCP mirror (``CodexSharedSetup``), which crowd's
    ///   boot scaffold writes for terminal sessions.
    ///
    /// Codex's runner reads none of Claude's settings, so nothing else is
    /// written. ⚠️ Writes `$CODEX_HOME/config.toml`: tests replace it with
    /// ``codexRuntimeLaunchPreparer``.
    ///
    /// A review (crow#1875) gets the launch gate only, which strips the
    /// clone's `.codex/` and seeds no trust (`shouldSeedFolderTrust`), as
    /// for its terminal launch (CROW-1406). Its runner marks the clone
    /// untrusted and reads none of its project docs (`review_isolation`), so
    /// hooks or an `env` block written into the clone would never load; they
    /// would only put Crow's files in the PR head's working tree.
    func prepareCodexRuntimeLaunch(_ session: Session, path: String) {
        if let preparer = codexRuntimeLaunchPreparer {
            preparer(session, path)
            return
        }
        let crowPath = ClaudeHookConfigWriter.resolveCrowBinary(devRoot: ConfigStore.loadDevRoot())
        AgentLaunchController.prepareWorktreeForAgentLaunch(
            agentKind: .codex, sessionKind: session.kind, sessionID: session.id, worktreePath: path,
            ownership: AgentLaunchController.HookOwnership.snapshot(appState, crowPath: crowPath))
        if session.kind == .review { return }
        if let crowPath, let agent = AgentRegistry.shared.agent(for: .codex) {
            do {
                try agent.hookConfigWriter.writeHookConfig(worktreePath: path, sessionID: session.id, crowPath: crowPath)
            } catch {
                CrowLog.info("[AgentRuntime] Failed to write Codex hook config for session \(session.id.uuidString): \(error.localizedDescription)")
            }
        }
        ClaudeHookConfigWriter.writeGatewayEnv(dirPath: path, resolved: nil, toolEnvScriptPath: toolEnvScriptPath)
        let devRoot = ConfigStore.loadDevRoot()
        let mirror = devRoot.flatMap { ConfigStore.loadConfig(devRoot: $0) }?.defaults.mirrorClaudeMCPToCodex ?? true
        // The runner's own `CODEX_HOME` (its environment starts from
        // `ShellEnvironment.shared.env`), so its Codex reads what this writes.
        // That is crowd's own environment with only PATH replaced, so the
        // launch gate's trust seed above (`CodexHome.path()`) lands there too.
        let codexHome = CodexHome.path(environment: ShellEnvironment.shared.env)
        let added = CodexSharedSetup.install(devRoot: devRoot, codexHome: codexHome, mirrorClaudeMCP: mirror) { label, body in
            do {
                try body()
            } catch {
                CrowLog.info("[AgentRuntime] \(label) failed for session \(session.id.uuidString): \(error.localizedDescription)")
            }
        }
        if let line = CodexSharedSetup.mirrorLogLine(added: added, codexHome: codexHome) {
            CrowLog.info("[AgentRuntime] \(line)")
        }
    }

    /// An SDK OpenCode session's worktree (crow#2037): the launch gate a
    /// terminal launch runs, and none of what only a terminal needs.
    ///
    /// - Crow's plugin in the worktree's `.opencode/plugins/`, which a
    ///   terminal launch left, is removed: the runner reports the session's
    ///   state, and the plugin would report it again. The global one stays,
    ///   for the user's own `opencode`, and turns itself off in a runner's
    ///   server (`OpenCodeHookConfigWriter.sdkRuntimeCheck`).
    /// - `.claude/settings.local.json` is left alone, as at a terminal launch
    ///   (``AgentLaunchController/readsClaudeCompatSettings(_:)``): of
    ///   `.claude`, OpenCode reads `CLAUDE.md` and skills, not settings.
    /// - `AGENTS.md` and the MCP mirror in OpenCode's config are crowd's boot
    ///   scaffold's, as for a terminal session. The runner's OpenCode reads
    ///   the user's config, so both reach it.
    func prepareOpencodeRuntimeLaunch(_ session: Session, path: String) {
        let crowPath = ClaudeHookConfigWriter.resolveCrowBinary(devRoot: ConfigStore.loadDevRoot())
        AgentLaunchController.prepareWorktreeForAgentLaunch(
            agentKind: .openCode, sessionKind: session.kind, sessionID: session.id, worktreePath: path,
            ownership: AgentLaunchController.HookOwnership.snapshot(appState, crowPath: crowPath))
        AgentRegistry.shared.agent(for: .openCode)?.hookConfigWriter.removeHookConfig(worktreePath: path)
    }

    /// An SDK Grok Build session's worktree (crow#2042): the launch gate a
    /// terminal launch runs, with Grok's folder trust (`GrokTrustSeeder`), so
    /// the project's own Grok config loads as it does there. Then:
    ///
    /// - Crow's hooks in the worktree's `.grok/hooks/crow.json`, which a
    ///   terminal launch left, are removed: the runner reports the session's
    ///   state, and the hooks would report it again.
    /// - A gateway `env` block a Claude launch left in
    ///   `.claude/settings.local.json` is cleared: Grok compat-loads that
    ///   file, and the block holds the key (#861).
    /// - `AGENTS.md` and the MCP mirror in Grok's config are crowd's boot
    ///   scaffold's, as for a terminal session.
    ///
    /// ⚠️ The gate writes `$GROK_HOME/trusted_folders.toml`: tests replace it
    /// with ``grokRuntimeLaunchGate``.
    func prepareGrokRuntimeLaunch(_ session: Session, path: String) {
        if let gate = grokRuntimeLaunchGate {
            gate(session, path)
        } else {
            let crowPath = ClaudeHookConfigWriter.resolveCrowBinary(devRoot: ConfigStore.loadDevRoot())
            AgentLaunchController.prepareWorktreeForAgentLaunch(
                agentKind: .grok, sessionKind: session.kind, sessionID: session.id, worktreePath: path,
                ownership: AgentLaunchController.HookOwnership.snapshot(appState, crowPath: crowPath))
        }
        AgentRegistry.shared.agent(for: .grok)?.hookConfigWriter.removeHookConfig(worktreePath: path)
        ClaudeHookConfigWriter.writeGatewayEnv(dirPath: path, resolved: nil, toolEnvScriptPath: toolEnvScriptPath)
    }

    /// An SDK Antigravity session's worktree (crow#2044): what a terminal
    /// launch does, the launch gate and the mirror of the user's Jira MCP server
    /// in Antigravity's own config, but without Crow's hooks. The `crow` group a
    /// terminal launch left in the worktree's `.agents/hooks.json` is removed:
    /// the runner reports the session's state, and the hooks would report it
    /// again. The user's own hooks stay.
    ///
    /// ⚠️ The mirror writes `~/.gemini/config/mcp_config.json`: tests replace
    /// both with ``antigravityRuntimeLaunchGate``.
    func prepareAntigravityRuntimeLaunch(_ session: Session, path: String) {
        if let gate = antigravityRuntimeLaunchGate {
            gate(session, path)
        } else {
            let crowPath = ClaudeHookConfigWriter.resolveCrowBinary(devRoot: ConfigStore.loadDevRoot())
            AgentLaunchController.prepareWorktreeForAgentLaunch(
                agentKind: .antigravity, sessionKind: session.kind, sessionID: session.id, worktreePath: path,
                ownership: AgentLaunchController.HookOwnership.snapshot(appState, crowPath: crowPath))
            syncAntigravityMCPBridge()
        }
        AgentRegistry.shared.agent(for: .antigravity)?.hookConfigWriter.removeHookConfig(worktreePath: path)
    }

    /// The extra `start` options a session's runner gets. Every work, review
    /// and job session gets `skills_plugin`, the folder of Crow's session
    /// skills (``SessionSkills``, crow#1989), when it is installed. It is
    /// Crow's own folder outside the clone, so a review can take it. Then: a
    /// Claude Code review's settings sources and flag settings (``ReviewSDKLaunch``); a
    /// Codex session's `exclude_env` and, when its gateway routes Codex,
    /// `gateway` (``AgentRuntimeEnvironment/codexStartOptions(gateway:)``, read
    /// from config only: no header is resolved), and for a Codex review
    /// `review_isolation` (crow#1875); an OpenCode session's `exclude_env` and
    /// `gateway` (crow#2037), and `review_isolation` for a review (crow#2039); a
    /// Grok Build session's `exclude_env` and `gateway` (crow#2042), and an
    /// Antigravity session's `exclude_env` (crow#2044), both with no
    /// `skills_plugin`, which their runner doesn't take; nothing for any other session. A Codex
    /// session's gateway is the one its terminal launch would route through
    /// (``codexCandidateGateway(for:)``): a Manager's by the Manager rule
    /// (CROW-1478), any other session's by its workspace.
    public func agentRuntimeStartOptions(sessionID: UUID) -> [String: JSONValue] {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else { return [:] }
        var options = harnessStartOptions(session)
        if !session.isManager, ![.grok, .antigravity].contains(session.agentKind), let plugin = SessionSkills.installedPlugin(devRoot: managerDevRoot()) {
            options["skills_plugin"] = .string(plugin)
        }
        return options
    }

    private func harnessStartOptions(_ session: Session) -> [String: JSONValue] {
        if session.agentKind == .codex {
            return AgentRuntimeEnvironment.codexStartOptions(
                gateway: codexCandidateGateway(for: session), review: session.kind == .review)
        }
        if session.agentKind == .openCode {
            return AgentRuntimeEnvironment.opencodeStartOptions(
                gateway: codexCandidateGateway(for: session), review: session.kind == .review)
        }
        if session.agentKind == .grok {
            return AgentRuntimeEnvironment.grokStartOptions(gateway: codexCandidateGateway(for: session))
        }
        if session.agentKind == .antigravity { return AgentRuntimeEnvironment.antigravityStartOptions() }
        guard session.kind == .review else { return [:] }
        // The `crow` a terminal launch writes into its hooks (tests inject one).
        return ReviewSDKLaunch.startOptions(sessionID: session.id, crowPath: handoffCrowBinary())
    }

    /// Put a Claude Code review runner's gateway in its environment
    /// (``AgentRuntimeEnvironment/applyReviewGateway(_:resolved:toolEnvScriptPath:)``).
    /// Does nothing for any other session, whose headers come from its
    /// worktree's `settings.local.json`.
    ///
    /// A Codex review (crow#1875) gets none of Claude's gateway variables:
    /// `codex app-server` passes its environment to every command it runs,
    /// so `ANTHROPIC_CUSTOM_HEADERS` there would hand the key to the PR's
    /// code. Its gateway is Codex's own (``applyCodexRunnerGateway(_:sessionID:)``).
    ///
    /// ⚠️ Resolves the gateway with `workspaceGatewayResolved`, which runs
    /// `op read` per header. Launch path only.
    public func applyReviewRunnerGateway(_ env: inout [String: String], sessionID: UUID) {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }), session.kind == .review else {
            return
        }
        guard session.agentKind == .claudeCode else {
            AgentRuntimeEnvironment.applyReviewGateway(&env, resolved: nil, toolEnvScriptPath: toolEnvScriptPath)
            return
        }
        AgentRuntimeEnvironment.applyReviewGateway(
            &env, resolved: workspaceGatewayResolved(for: sessionID), toolEnvScriptPath: toolEnvScriptPath)
    }

    /// Put an SDK Codex session's gateway key in its runner's environment
    /// (crow#1872, ``AgentRuntimeEnvironment/applyCodexGateway(_:key:sessionID:)``):
    /// set when its gateway routes Codex (the same check as
    /// ``AgentRuntimeEnvironment/codexStartOptions(gateway:)``), removed otherwise. Does
    /// nothing for any other session.
    ///
    /// ⚠️ Resolves the key with `CodexGatewayArgs.resolveKey`, which runs
    /// `op read` for an `op://` reference. Launch path only.
    public func applyCodexRunnerGateway(_ env: inout [String: String], sessionID: UUID) {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }), session.agentKind == .codex else {
            return
        }
        let gateway = codexCandidateGateway(for: session)
        guard let gateway, case .success = CodexGatewayArgs.runtimeRoute(for: gateway) else {
            AgentRuntimeEnvironment.applyCodexGateway(&env, key: nil, sessionID: sessionID)
            return
        }
        // A key that won't resolve still routes: Codex omits the header and
        // Corveil refuses loudly, as on the terminal path.
        AgentRuntimeEnvironment.applyCodexGateway(
            &env, key: CodexGatewayArgs.resolveKey(gateway) ?? "", sessionID: sessionID)
    }

    /// Put the gateway key of an SDK session that a relay routes (OpenCode's,
    /// crow#2037, and Grok Build's, crow#2042) in its runner's environment,
    /// under the names a Codex runner's has: set when its gateway routes the
    /// agent, removed otherwise. Only the runner's relay reads it; the agent
    /// never gets it. Does nothing for any other session.
    ///
    /// ⚠️ Resolves the key, which runs `op read` for an `op://` reference.
    /// Launch path only.
    public func applyRelayRunnerGateway(_ env: inout [String: String], sessionID: UUID) {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              let agent = AgentRuntimeEnvironment.relayAgentName(session.agentKind) else { return }
        let gateway = codexCandidateGateway(for: session)
        guard let gateway, case .gateway = AgentRuntimeEnvironment.relayRoute(for: gateway, agent: agent) else {
            AgentRuntimeEnvironment.applyCodexGateway(&env, key: nil, sessionID: sessionID)
            return
        }
        AgentRuntimeEnvironment.applyCodexGateway(
            &env, key: CodexGatewayArgs.resolveKey(gateway) ?? "", sessionID: sessionID)
    }

    /// Why an OpenCode, Grok Build or Antigravity session can't go through its workspace's gateway with
    /// the environment ``applyRelayRunnerGateway(_:sessionID:)`` made, nil
    /// when it can or has none to go through (crow#2037, ADR 0050): the
    /// gateway takes no key Crow knows, or the key couldn't be read. The start
    /// is refused with it. An Antigravity session is refused for having a
    /// gateway at all (crow#2044,
    /// ``AgentRuntimeEnvironment/noRouteRefusal(for:agent:)``). Nil for any other agent.
    public func relayGatewayRefusal(sessionID: UUID, environment: [String: String]) -> String? {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else { return nil }
        guard let agent = AgentRuntimeEnvironment.relayAgentName(session.agentKind) else {
            guard session.agentKind == .antigravity else { return nil }
            return AgentRuntimeEnvironment.noRouteRefusal(for: codexCandidateGateway(for: session), agent: .antigravity)
        }
        return AgentRuntimeEnvironment.relayRefusal(
            for: codexCandidateGateway(for: session), agent: agent, environment: environment)
    }

    /// The folder an SDK Manager runs in: the one its terminal would. The
    /// primary Manager runs at the development root; an extra Manager in its
    /// identity folder under `.crow/managers/` (ADR 0028), so its conversation
    /// and hook config are its own. An extra Manager whose agent pane is still
    /// open (one switching over) keeps that pane's folder, moved out of a
    /// shared development root the way `handoffExtraManager` moves it.
    ///
    /// The primary never takes its pane's folder (crow#1348): that folder may
    /// be one a `crowd` without a configured root saved (its process CWD),
    /// where the `/crow-*` skills don't exist. Only with no development root
    /// configured does it fall back to the pane's folder.
    func managerRuntimeCwd(_ session: Session) -> String? {
        let pane = appState.terminals(for: session.id).first { $0.isAgentSurface(session: session) }
        return ManagerIdentity.runtimeCwd(
            sessionID: session.id, isPrimary: session.id == AppState.managerSessionID,
            paneCwd: pane?.cwd, devRoot: managerDevRoot())
    }

    /// The folder ``managerRuntimeCwd(_:)`` gives once the Manager's agent
    /// pane has closed: where its runner starts after `set-runtime` closes
    /// that pane (crow#1874), and where its terminal opens when it leaves the
    /// SDK. An extra Manager's pane may have had a folder of its own (a
    /// Manager job's), which neither takes. A Codex thread resumes only in
    /// the folder it was recorded in, so the switch checks it against this.
    func managerRunnerCwd(_ session: Session) -> String? {
        ManagerIdentity.runtimeCwd(
            sessionID: session.id, isPrimary: session.id == AppState.managerSessionID,
            paneCwd: nil, devRoot: managerDevRoot())
    }

    /// An SDK Manager's launch: the hook config, folder trust and gateway env
    /// its terminal launch writes (`SessionSurfaceController.prepareManagerLaunch`),
    /// in its own folder. Returns that folder.
    private func prepareManagerRuntimeLaunch(_ session: Session) -> String? {
        guard let cwd = managerRuntimeCwd(session) else { return nil }
        if session.id != AppState.managerSessionID, let root = managerDevRoot(),
           cwd == ManagerIdentity.directory(devRoot: root, sessionID: session.id) {
            ManagerIdentity.prepareDirectory(at: cwd, orchestrationRoot: root)
        }
        if let preparer = managerLaunchPreparer {
            preparer(session, cwd)
        } else {
            surfaces.prepareManagerLaunch(session, cwd: cwd)
        }
        // Crow's terminal plugin, as for a worktree
        // (``prepareOpencodeRuntimeLaunch(_:path:)``): the runner reports the
        // Manager's state itself.
        if session.agentKind == .openCode {
            AgentRegistry.shared.agent(for: .openCode)?.hookConfigWriter.removeHookConfig(worktreePath: cwd)
        }
        return cwd
    }

    /// The folders an SDK session's agent may use besides its own: an extra
    /// Manager's development root, which a Claude Code terminal passes as
    /// `--add-dir` (`ManagerIdentity.additionalDirectory`). A Codex Manager's
    /// runner gets it too (crow#1875), as a writable root of its sandbox, so
    /// it can create worktrees from its identity folder, and an OpenCode
    /// Manager's (crow#2039), as a folder it isn't asked about for being
    /// outside its own. Nothing else, ever:
    /// no blanket list (ADR 0004).
    public func agentRuntimeAdditionalDirectories(sessionID: UUID) -> [String] {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }), session.isManager,
              let cwd = managerRuntimeCwd(session),
              let extra = ManagerIdentity.extraManagerRoot(for: session, cwd: cwd, devRoot: managerDevRoot())
        else { return [] }
        return [extra]
    }
}
