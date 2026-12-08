import CrowClaude
import CrowCore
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
}
