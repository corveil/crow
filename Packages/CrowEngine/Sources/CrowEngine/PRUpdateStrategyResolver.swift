import Foundation
import CrowCore

/// Resolves which ``PRUpdateStrategy`` applies to a session (CROW-1544).
///
/// The workspace is the one owning the session's worktree — the first folder
/// under the dev root in the primary worktree's path, the same rule the gateway
/// lookup's path fast path uses. That workspace's `prUpdateStrategy` wins; any
/// session without one (no worktree, a worktree outside a configured workspace,
/// or a workspace with no override) gets the global
/// `autoRespond.prUpdateStrategy`. A missing config means `.rebase`.
///
/// One resolver for both callers, so auto-rebase's own push and the
/// `fixConflicts` prompt it hands off can't disagree about the strategy.
public enum PRUpdateStrategyResolver {
    /// Pure: no `AppState`, so it is unit-testable as a table.
    public static func strategy(
        config: AppConfig?, primaryWorktreePath: String?, devRoot: String
    ) -> PRUpdateStrategy {
        guard let config else { return .default }
        let workspaceName = primaryWorktreePath.flatMap {
            ManagerSessionController.workspaceName(forWorktreePath: $0, devRoot: devRoot)
        }
        return config.prUpdateStrategy(forWorkspaceNamed: workspaceName)
    }

    /// The session's strategy, from its primary worktree (or its first, matching
    /// how `AutoRebaseController.attemptRebase` picks the worktree it updates).
    @MainActor
    public static func strategy(
        forSessionID sessionID: UUID, appState: AppState, config: AppConfig?, devRoot: String
    ) -> PRUpdateStrategy {
        let worktrees = appState.worktrees(for: sessionID)
        let primary = worktrees.first(where: { $0.isPrimary }) ?? worktrees.first
        return strategy(config: config, primaryWorktreePath: primary?.worktreePath, devRoot: devRoot)
    }
}
