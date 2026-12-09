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
    /// Returns the worktree path, or nil when the session has none.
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
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              let worktree = appState.primaryWorktree(for: sessionID) else { return nil }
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
}
