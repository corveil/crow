import CrowCore
import CrowGit
import CrowProvider
import Foundation

/// What the auto-merge, auto-rebase and re-request watchers reach outside
/// `crowd` for (crow#1974): the PR host, git, the clock, and the task an
/// attempt runs in.
///
/// The CI queue controller has had this seam from the start
/// (``CIQueueController/IO``). These watchers built their own, so nothing could
/// run them all together against one fake GitHub. The merge pipeline
/// simulator does, through this. ``live(providerManager:)`` is what `crowd`
/// uses.
@MainActor
struct MergeControllerIO {
    /// The PR host for a provider; nil for one with no code surface.
    var codeBackend: (Provider) -> CodeBackend?
    /// Brings a session's branch up to date with its base.
    var git: any BranchUpdating
    var now: () -> Date
    /// Runs one attempt (enable, direct merge, update-branch, rebase, label,
    /// disarm, re-request) after the current pass. A test collects the attempts instead
    /// and awaits them in order, so a run always gives the same result.
    var spawn: (@escaping @MainActor () async -> Void) -> Void

    static func live(providerManager: ProviderManager) -> MergeControllerIO {
        MergeControllerIO(
            codeBackend: { providerManager.codeBackend(for: $0) },
            git: PerCloneBranchUpdating(),
            now: { Date() },
            spawn: { attempt in Task { await attempt() } })
    }
}

/// The git operations auto-rebase needs, as ``GitManager`` does them.
protocol BranchUpdating: Sendable {
    func behindBase(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> BaseBehindState
    func baseBehindSince(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> BaseBehindSince
    func mergeConflictsWithBase(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> BaseConflictState
    func rebaseOntoBase(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> RebaseOutcome
    func mergeBaseIntoBranch(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> RebaseOutcome
}

extension GitManager: BranchUpdating {}

/// Each clone's git work in its own line, so a remote that stops answering
/// keeps only its own repository's pull requests waiting.
struct PerCloneBranchUpdating: BranchUpdating {
    var git = GitManager()

    func behindBase(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> BaseBehindState {
        await git.forClone(at: worktreePath).behindBase(
            worktreePath: worktreePath, branch: branch, baseBranch: baseBranch, head: head)
    }

    func baseBehindSince(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> BaseBehindSince {
        await git.forClone(at: worktreePath).baseBehindSince(
            worktreePath: worktreePath, branch: branch, baseBranch: baseBranch, head: head)
    }

    func mergeConflictsWithBase(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> BaseConflictState {
        await git.forClone(at: worktreePath).mergeConflictsWithBase(
            worktreePath: worktreePath, branch: branch, baseBranch: baseBranch, head: head)
    }

    func rebaseOntoBase(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> RebaseOutcome {
        await git.forClone(at: worktreePath).rebaseOntoBase(
            worktreePath: worktreePath, branch: branch, baseBranch: baseBranch, head: head)
    }

    func mergeBaseIntoBranch(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> RebaseOutcome {
        await git.forClone(at: worktreePath).mergeBaseIntoBranch(
            worktreePath: worktreePath, branch: branch, baseBranch: baseBranch, head: head)
    }
}
