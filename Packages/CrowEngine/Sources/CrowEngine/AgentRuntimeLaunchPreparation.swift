import CrowClaude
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
    @discardableResult
    public func prepareAgentRuntimeLaunch(sessionID: UUID) -> String? {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else { return nil }
        if session.isManager { return prepareManagerRuntimeLaunch(session) }
        guard let worktree = appState.primaryWorktree(for: sessionID) else { return nil }
        let path = worktree.worktreePath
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

    /// The extra `start` options a session's runner gets: a review's settings
    /// sources and flag settings (``ReviewSDKLaunch``), nothing for any other
    /// session.
    public func agentRuntimeStartOptions(sessionID: UUID) -> [String: JSONValue] {
        guard appState.sessions.first(where: { $0.id == sessionID })?.kind == .review else { return [:] }
        // The `crow` a terminal launch writes into its hooks (tests inject one).
        return ReviewSDKLaunch.startOptions(sessionID: sessionID, crowPath: handoffCrowBinary())
    }

    /// Put a review runner's gateway in its environment
    /// (``AgentRuntimeEnvironment/applyReviewGateway(_:resolved:toolEnvScriptPath:)``).
    /// Does nothing for any other session, whose headers come from its
    /// worktree's `settings.local.json`.
    ///
    /// ⚠️ Resolves the gateway with `workspaceGatewayResolved`, which runs
    /// `op read` per header. Launch path only.
    public func applyReviewRunnerGateway(_ env: inout [String: String], sessionID: UUID) {
        guard appState.sessions.first(where: { $0.id == sessionID })?.kind == .review else { return }
        AgentRuntimeEnvironment.applyReviewGateway(
            &env, resolved: workspaceGatewayResolved(for: sessionID), toolEnvScriptPath: toolEnvScriptPath)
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
        let devRoot = managerDevRoot()
        let pane = appState.terminals(for: session.id).first { $0.isAgentSurface(session: session) }
        if session.id == AppState.managerSessionID { return devRoot ?? pane?.cwd }
        guard let requested = pane?.cwd ?? devRoot else { return nil }
        return ManagerIdentity.resolvedCwd(
            requested: requested, sessionID: session.id, isPrimary: false, devRoot: devRoot)
    }

    /// The agent pane's folder of a Manager whose runtime folder differs
    /// from it (crow#1348): where its terminal conversation ran, and so where
    /// Claude Code keeps that conversation's transcript. Nil for any other
    /// session, or when the two match.
    func managerPaneCwdIfMoved(_ session: Session) -> String? {
        guard session.isManager,
              let pane = appState.terminals(for: session.id).first(where: { $0.isAgentSurface(session: session) }),
              let runtimeCwd = managerRuntimeCwd(session),
              !ManagerSessionController.isSameDirectory(pane.cwd, runtimeCwd) else { return nil }
        return pane.cwd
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
        return cwd
    }

    /// The folders an SDK session's agent may use besides its own: an extra
    /// Manager's development root, which its terminal passes as `--add-dir`
    /// (`ManagerIdentity.additionalDirectory`). Nothing else, ever: no
    /// blanket list (ADR 0004).
    public func agentRuntimeAdditionalDirectories(sessionID: UUID) -> [String] {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }), session.isManager,
              let cwd = managerRuntimeCwd(session),
              let extra = ManagerIdentity.additionalDirectory(for: session, cwd: cwd, devRoot: managerDevRoot())
        else { return [] }
        return [extra]
    }
}
