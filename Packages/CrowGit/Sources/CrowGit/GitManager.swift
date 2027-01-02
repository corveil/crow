import Foundation
import CrowCore

/// Discovers git repos across workspaces and manages worktrees.
///
/// Runs one git command at a time, and no operation here ever suspends partway,
/// so two on one manager never interleave. Git operations on different clones
/// share nothing, so a caller that works on many takes ``forClone(at:)``: then a
/// remote that stops answering holds up its own clone and no other.
public actor GitManager {
    /// Workspace config is only needed by `discoverRepos`. Operations that
    /// act on an explicit path (worktree create/remove, `rebaseOntoBase`)
    /// don't use it, so it's optional and the no-arg `init()` lets callers
    /// that only rebase (e.g. IssueTracker) construct one without plumbing
    /// `WorkspaceConfig` through.
    private let config: WorkspaceConfig?

    /// How long a command that talks to a remote may print nothing before it is
    /// stopped. Not how long it may take: a fetch that is moving data says so
    /// about once a second (`--progress`), however slow the link or big the repo.
    struct SilenceLimits: Sendable {
        /// `fetch` and `ls-remote`. A healthy fetch of a 2.3 GB clone was never
        /// silent for 3 s.
        var fetch: TimeInterval = 120
        /// Longer, because a repo's `pre-push` hook runs inside the push and may
        /// run its tests without a word.
        var push: TimeInterval = 600
    }

    /// Asked before each command, so a test can change its mind.
    private let limits: @Sendable () -> SilenceLimits
    /// What git runs with; `nil` is the daemon's own. Tests put a fake `ssh` here.
    private let environment: [String: String]?
    private let clones = ManagersByClone()
    private let executor = BlockingExecutor()

    /// git blocks the thread it runs on, for minutes when a remote is slow. This
    /// actor therefore has a thread of its own rather than one of Swift's few.
    public nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    /// Crow's own rewrite of a branch, being pushed. Kept on record when the push
    /// was stopped at its limit, so nobody knows whether the remote took it, or
    /// when it failed and an edit was in the way of dropping the rewrite.
    private struct UnconfirmedPush {
        /// The remote head the branch was updated from.
        let from: String
        /// The updated head. See ``ownRewrite(of:worktreePath:)``.
        let to: String
    }

    /// By worktree path. In memory: after a restart such a branch is reported as
    /// diverged, as it always was.
    private var unconfirmedPushes: [String: UnconfirmedPush] = [:]

    public init(config: WorkspaceConfig? = nil) {
        self.init(config: config, limits: { SilenceLimits() }, environment: nil)
    }

    init(
        config: WorkspaceConfig? = nil, limits: @escaping @Sendable () -> SilenceLimits,
        environment: [String: String]?
    ) {
        self.config = config
        self.limits = limits
        self.environment = environment
    }

    /// The manager for the clone that `path`, a clone or one of its worktrees,
    /// belongs to: always the same one for the same clone, so work on one clone
    /// keeps its order. This manager itself when the clone can't be told.
    public nonisolated func forClone(at path: String) -> GitManager {
        guard let clone = Self.commonDir(of: path) else { return self }
        return clones.manager(for: clone) {
            GitManager(config: config, limits: limits, environment: environment)
        }
    }

    /// The git directory that the worktrees of one clone share, with symlinks
    /// resolved, read from `.git` without running git. `nil` when `path` has no
    /// `.git` Crow understands.
    static func commonDir(of path: String) -> String? {
        let dotGit = URL(fileURLWithPath: path).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue { return dotGit.resolvingSymlinksInPath().path }
        // A linked worktree: `gitdir: <clone>/.git/worktrees/<name>`, and in
        // there `commondir` leads back to `<clone>/.git`.
        func line(_ url: URL) -> String? {
            (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let pointer = line(dotGit), pointer.hasPrefix("gitdir:") else { return nil }
        let gitDir = URL(
            fileURLWithPath: pointer.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces),
            relativeTo: URL(fileURLWithPath: path, isDirectory: true))
        // No `commondir`: a submodule, or a clone with a separate git directory.
        guard let common = line(gitDir.appendingPathComponent("commondir")), !common.isEmpty else {
            return gitDir.resolvingSymlinksInPath().path
        }
        return URL(fileURLWithPath: common, relativeTo: URL(fileURLWithPath: gitDir.path, isDirectory: true))
            .resolvingSymlinksInPath().path
    }

    /// Discover all git repositories under devRoot.
    public func discoverRepos() async throws -> [RepoInfo] {
        guard let config else { return [] }
        let devRoot = config.devRoot
        let fm = FileManager.default
        guard let workspaceDirs = try? fm.contentsOfDirectory(atPath: devRoot) else {
            return []
        }

        var repos: [RepoInfo] = []
        for wsDir in workspaceDirs {
            let wsPath = (devRoot as NSString).appendingPathComponent(wsDir)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: wsPath, isDirectory: &isDir), isDir.boolValue else { continue }
            guard !config.defaults.excludeDirs.contains(wsDir) else { continue }
            // crow-reviews holds transient PR-review clones (full clones that
            // resolve to the same org/repo slug as the canonical checkout); never
            // discover them or they'd duplicate the real repo in the summary scan.
            guard !DevRootLayout.isReservedWorkspaceName(wsDir) else { continue }

            let wsConfig = config.workspaces[wsDir]
            repos += Self.repos(
                inWorkspaceFolder: wsPath, workspace: wsDir,
                provider: wsConfig?.provider ?? config.defaults.provider,
                cli: wsConfig?.cli ?? config.defaults.cli,
                host: wsConfig?.host)
        }
        return repos
    }

    /// The repositories cloned directly in one workspace folder, sorted by
    /// name: each child folder whose `.git` is a directory. A worktree (its
    /// `.git` is a file) and anything else are skipped. ``discoverRepos()``
    /// runs this for every workspace folder; `workspace-repos` (crow#1834)
    /// for one. Empty when the folder can't be read.
    public static func repos(
        inWorkspaceFolder wsPath: String, workspace: String, provider: String, cli: String, host: String?
    ) -> [RepoInfo] {
        let fm = FileManager.default
        guard let repoDirs = try? fm.contentsOfDirectory(atPath: wsPath) else { return [] }
        var repos: [RepoInfo] = []
        for repoDir in repoDirs {
            let repoPath = (wsPath as NSString).appendingPathComponent(repoDir)
            let gitPath = (repoPath as NSString).appendingPathComponent(".git")
            var gitIsDir: ObjCBool = false

            // Only include actual repos (not worktrees — .git is a directory, not a file)
            guard fm.fileExists(atPath: gitPath, isDirectory: &gitIsDir), gitIsDir.boolValue else { continue }

            repos.append(RepoInfo(
                name: repoDir,
                path: repoPath,
                workspace: workspace,
                provider: provider,
                cli: cli,
                host: host
            ))
        }
        return repos.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.name < $1.name : order == .orderedAscending
        }
    }

    /// Create a worktree for a repo.
    ///
    /// If the branch already exists on the remote, the worktree tracks it.
    /// Otherwise, a new branch is created from the repo's default branch with `--no-track`
    /// to prevent accidental pushes to the default branch.
    ///
    /// If creation fails because a local branch with the same name already exists,
    /// the conflicting branch is deleted and the operation is retried once.
    public func createWorktree(repoPath: String, worktreePath: String, branch: String) async throws {
        // Check if branch exists on remote
        let lsRemote = try await runRemote(["git", "-C", repoPath, "ls-remote", "--heads", "origin", branch])
        let branchExistsOnRemote = !lsRemote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        _ = try await runRemote(["git", "-C", repoPath, "fetch", "origin"])

        if branchExistsOnRemote {
            try await createWorktreeWithRetry(repoPath: repoPath, worktreePath: worktreePath, args: [
                "git", "-C", repoPath, "worktree", "add", worktreePath,
                "-b", branch, "--track", "origin/\(branch)",
            ], branch: branch)
        } else {
            let defaultBranch = try await resolveDefaultBranch(repoPath: repoPath)
            try await createWorktreeWithRetry(repoPath: repoPath, worktreePath: worktreePath, args: [
                "git", "-C", repoPath, "worktree", "add", worktreePath,
                "-b", branch, "--no-track", "origin/\(defaultBranch)",
            ], branch: branch)
        }
    }

    /// Remove a worktree.
    public func removeWorktree(repoPath: String, worktreePath: String) async throws {
        _ = try await run(["git", "-C", repoPath, "worktree", "remove", worktreePath])
    }

    // MARK: - Rebase

    /// How far `origin/<branch>` trails `origin/<baseBranch>` — the question
    /// GitHub's `mergeStateStatus == "BEHIND"` is *trying* to answer, asked of
    /// git instead (#944).
    ///
    /// Deliberately compares the two **remote** refs, not `HEAD`. Behind-ness is
    /// a property of the PR head, not of whatever the local worktree happens to
    /// be on, and every worktree-shaped answer (dirty, ahead, diverged) belongs
    /// to `rebaseOntoBase`, which reports each one properly. A `HEAD`-based
    /// probe would read a locally-rebased-but-unpushed branch as up to date and
    /// silently swallow the `.outOfSyncWithRemote(.ahead)` deferral.
    ///
    /// Cheap by design: one fetch and one `rev-list --count`, so a caller can
    /// run it before spending a provider API call on a PR that needs nothing.
    ///
    /// For a fork PR (`head: .fork`), "the remote head" is the branch on the
    /// fork, fetched by URL into a Crow-owned ref (#1590); the base still comes
    /// from `origin`. A head branch that doesn't exist on its remote reports
    /// `.headUnavailable` rather than `.unknown`, so the caller can skip it
    /// instead of retrying a fetch that can never succeed.
    public func behindBase(
        worktreePath: String,
        branch: String,
        baseBranch: String,
        head: HeadRemote = .origin
    ) async -> BaseBehindState {
        let head = await resolvingForkURL(worktreePath: worktreePath, head: head)
        do {
            let headRef = try await fetchBaseAndHead(
                worktreePath: worktreePath, branch: branch, baseBranch: baseBranch, head: head)
            let out = try await run([
                "git", "-C", worktreePath, "rev-list", "--count",
                "\(headRef)..origin/\(baseBranch)",
            ])
            // `run` returns stdout untrimmed, and `Int("7\n")` is nil — so the
            // trim is load-bearing, and a parse failure must not read as zero.
            guard let count = Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                return .unknown("unparseable rev-list output: \(out.prefix(100))")
            }
            return count == 0 ? .upToDate : .behind(count)
        } catch let missing as HeadRefMissing {
            return .headUnavailable(missing.description)
        } catch let error as GitError where error.isTimeout {
            return .timedOut(error.errorDescription ?? "git timed out")
        } catch let error as GitError {
            return .unknown(error.errorDescription ?? "git error")
        } catch {
            return .unknown(error.localizedDescription)
        }
    }

    /// How long the PR head has gone without its base's newer commits
    /// (crow#1811): the commit date of the oldest commit on
    /// `origin/<baseBranch>`'s first-parent line that the head doesn't have.
    ///
    /// Reads the refs ``behindBase(worktreePath:branch:baseBranch:head:)``
    /// just fetched and fetches nothing itself, so call it after that probe.
    /// The head ref is `origin/<branch>`, or a fork head's Crow-owned ref.
    ///
    /// Why not the merge-base's own date: a base that sat quiet for weeks gives
    /// a PR branched yesterday a weeks-old merge-base the moment it moves
    /// again. What makes an old PR risky to rebase is how long the base has
    /// been changing without it, which is when the first commit it lacks
    /// landed. First-parent, because a merged branch's commits keep the dates
    /// they were written on, not the date they reached the base; a squash or a
    /// merge commit on the base is dated when it landed.
    public func baseBehindSince(
        worktreePath: String,
        branch: String,
        baseBranch: String,
        head: HeadRemote = .origin
    ) async -> BaseBehindSince {
        let headRef: String
        switch head {
        case .origin: headRef = "origin/\(branch)"
        case .fork: headRef = Self.forkHeadRef(branch: branch)
        }
        do {
            // Newest first; the last line is the oldest commit the head lacks.
            let out = try await run([
                "git", "-C", worktreePath, "log", "--first-parent", "--format=%ct",
                "\(headRef)..origin/\(baseBranch)", "--",
            ])
            return Self.parseBaseBehindSince(logOutput: out)
        } catch let error as GitError {
            return .unknown(error.errorDescription ?? "git error")
        } catch {
            return .unknown(error.localizedDescription)
        }
    }

    /// The oldest `%ct` timestamp in `git log --format=%ct` output (its last
    /// line). Pure so the parse is testable without git.
    static func parseBaseBehindSince(logOutput: String) -> BaseBehindSince {
        let lines = logOutput.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let last = lines.last else { return .notBehind }
        guard let seconds = TimeInterval(last) else {
            return .unknown("unparseable commit date: \(last.prefix(100))")
        }
        return .since(Date(timeIntervalSince1970: seconds))
    }

    /// Whether merging `origin/<baseBranch>` into the PR head would conflict
    /// (crow#1972), for when the host hasn't worked it out: GitHub answers
    /// `UNKNOWN` just after the base moves, and GitLab's listing never says.
    ///
    /// Like ``baseBehindSince(worktreePath:branch:baseBranch:head:)``, reads
    /// the refs `behindBase` just fetched. `git merge-tree --write-tree` merges
    /// in memory, so no worktree or index is touched. It needs git 2.38; an
    /// older git answers `.unknown`.
    public func mergeConflictsWithBase(
        worktreePath: String,
        branch: String,
        baseBranch: String,
        head: HeadRemote = .origin
    ) async -> BaseConflictState {
        let headRef: String
        switch head {
        case .origin: headRef = "origin/\(branch)"
        case .fork: headRef = Self.forkHeadRef(branch: branch)
        }
        do {
            // `merge-tree` exits 1 for a ref it can't resolve too, not only
            // for conflicts. `merge-base` fails first on a missing ref.
            _ = try await run(["git", "-C", worktreePath, "merge-base", "origin/\(baseBranch)", headRef])
        } catch let error as GitError {
            return .unknown(error.errorDescription ?? "git error")
        } catch {
            return .unknown(error.localizedDescription)
        }
        do {
            _ = try await run([
                "git", "-C", worktreePath, "merge-tree", "--write-tree", "--name-only", "--no-messages",
                "origin/\(baseBranch)", headRef,
            ], discardingOutput: true)
            return .clean
        } catch GitError.commandFailed(_, 1, _) {
            // Exit 1 is "merged, with conflicts"; anything else is a failure.
            return .conflicts
        } catch let error as GitError {
            return .unknown(error.errorDescription ?? "git error")
        } catch {
            return .unknown(error.localizedDescription)
        }
    }

    /// Rebase the worktree's current branch onto `origin/<baseBranch>` and
    /// force-push it with `--force-with-lease`.
    ///
    /// Designed to run unattended from the IssueTracker poll loop, so it is
    /// deliberately conservative:
    /// - **Never touches a dirty tree.** A `git status --porcelain` check
    ///   short-circuits to `.dirtyWorktree` so we never clobber a Claude
    ///   session's in-progress edits. The one exception is Crow's own unstaged
    ///   edit to a tracked `.claude/settings.local.json` (CROW-1785): it is set
    ///   aside when the update would rewrite the file, and put back before
    ///   returning, whatever the outcome.
    /// - **Verifies HEAD is on `branch`** before rebasing, so a worktree that
    ///   was switched to another branch is left alone (`.failed`).
    /// - **Requires the local branch to match the remote PR head** before
    ///   rewriting. A branch that is *strictly behind* its remote is
    ///   fast-forwarded onto it first (loss-free — the tree is already known
    ///   clean), because that is the only way the rebase can target the head
    ///   the PR is actually about (#889). Only *ahead* and *diverged* yield
    ///   `.outOfSyncWithRemote`, so a force-push can't publish unpushed work
    ///   or revert remote commits.
    /// - **Aborts on conflict** to restore a clean checkout, then reports
    ///   `.conflicts` so the caller can hand resolution to a Claude session.
    /// - **Reports `.alreadyUpToDate` rather than pushing** when the branch
    ///   already contains the base, so a caller that can't tell in advance
    ///   (#944) gets a cheap, honest no-op instead of a phantom rebase.
    /// - **Merges instead** (as `mergeBaseIntoBranch`, `.mergedAndPushed`) when
    ///   the branch already has a merge of the base in it, such as an agent's
    ///   conflict resolution on a reviewed PR: a rebase would drop it.
    /// - **`--force-with-lease`** (against the remote head of `branch` fetched
    ///   at the start) so a concurrent push to the PR branch fails the lease
    ///   rather than being overwritten.
    ///
    /// Returns a `RebaseOutcome` instead of throwing: the caller branches on
    /// the result (push / delegate / defer / log) rather than catching.
    ///
    /// **Fork PRs** (`head: .fork`, #1590): the PR head is fetched from the
    /// fork's URL into `refs/crow/fork-heads/<branch>` — no remote is added to
    /// the worktree — and every "remote head" comparison above uses that ref.
    /// The push goes to the fork URL as `HEAD:refs/heads/<branch>`, never to
    /// `origin`. A URL push has no remote-tracking ref for a bare
    /// `--force-with-lease` to check, so the lease names the fetched fork head
    /// explicitly; when the PR reports a different head than the fork has,
    /// nothing is rewritten. A head branch missing from its remote, and a push
    /// the remote refuses for permissions, come back as `.skipped` rather than
    /// `.failed`: retrying can't change either answer.
    public func rebaseOntoBase(
        worktreePath: String,
        branch: String,
        baseBranch: String,
        head: HeadRemote = .origin
    ) async -> RebaseOutcome {
        // Resolved once: the push below must use the URL the fetch used.
        let head = await resolvingForkURL(worktreePath: worktreePath, head: head)
        // Crow's tracked `.claude/settings.local.json` may be set aside along
        // the way (CROW-1785); whatever happens, it goes back before we return.
        var parked: ParkedLocalSettings?
        let outcome = await rebaseOntoBase(
            worktreePath: worktreePath, branch: branch, baseBranch: baseBranch,
            resolvedHead: head, parked: &parked)
        await restoreLocalSettings(&parked, worktreePath: worktreePath)
        return outcome
    }

    private func rebaseOntoBase(
        worktreePath: String,
        branch: String,
        baseBranch: String,
        resolvedHead head: HeadRemote,
        parked: inout ParkedLocalSettings?
    ) async -> RebaseOutcome {
        do {
            let remoteSha: String
            switch try await prepareBranchForUpdate(
                worktreePath: worktreePath, branch: branch, baseBranch: baseBranch, head: head,
                parked: &parked
            ) {
            case .finished(let outcome): return outcome
            case .ready(let sha): remoteSha = sha
            }

            // `git rebase` drops merge commits, and with them any conflict
            // resolved in one, so the same conflict would come back each time
            // the base moves. Once the base was merged in, keep merging.
            if try await hasMergedBase(worktreePath: worktreePath, baseBranch: baseBranch) {
                return try await mergeAndPush(
                    worktreePath: worktreePath, branch: branch, baseBranch: baseBranch,
                    head: head, remoteSha: remoteSha, parked: &parked)
            }

            // `git rebase` refuses any unstaged change, and a hidden one it
            // would have to rewrite: at the checkout of the base, or at any
            // commit it replays (the tips can agree while a pick in between
            // writes the file). Set Crow's settings file aside if so.
            try await parkLocalSettingsIfNeeded(
                worktreePath: worktreePath, compareRefs: ["HEAD", "origin/\(baseBranch)"],
                replayedRange: "origin/\(baseBranch)..HEAD",
                requireClean: true, parked: &parked)

            // Attempt the rebase. A failure here is almost always conflicts.
            // `-c commit.gpgsign=false`: rewriting commits would otherwise try
            // to (re)sign each one, which can block on a pinentry/SSH-agent
            // prompt — fatal for an unattended background rebase.
            do {
                _ = try await run([
                    "git", "-C", worktreePath, "-c", "commit.gpgsign=false",
                    "rebase", "origin/\(baseBranch)",
                ], reflogAction: Self.reflogAction)
            } catch let error as GitError {
                // Distinguish a genuine conflict from other failures (e.g. a
                // bad base ref) by looking for unmerged paths — robust across
                // git versions, unlike matching stderr text. Always abort
                // afterward to restore a clean tree.
                let unmerged = (try? await run([
                    "git", "-C", worktreePath, "diff", "--name-only", "--diff-filter=U",
                ])) ?? ""
                _ = try? await run(["git", "-C", worktreePath, "rebase", "--abort"])
                guard unmerged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .conflicts
                }
                // Not a conflict — surface the failure rather than misleadingly
                // asking Claude to "resolve conflicts".
                if case .commandFailed(_, _, let stderr) = error {
                    return .failed("rebase failed: \(stderr.prefix(300))")
                }
                return .failed("rebase failed")
            }

            // Rebase succeeded cleanly — publish it.
            let rewrite = await ownRewrite(of: remoteSha, worktreePath: worktreePath)
            do {
                _ = try await runRemote(Self.pushArgs(
                    worktreePath: worktreePath, branch: branch, head: head, leaseOid: remoteSha))
            } catch let error as GitError where error.isTimeout {
                // The remote may have taken it before it went quiet. The next
                // attempt's fetch tells.
                unconfirmedPushes[worktreePath] = rewrite
                throw error
            } catch let error as GitError {
                if case .commandFailed(_, _, let stderr) = error {
                    // Someone else's fork, or a branch we may not write: no
                    // retry will change that, so don't spend the budget on it.
                    if Self.isPushPermissionDenied(stderr: stderr) {
                        // Put the branch back on the head we rebased from, so
                        // the worktree doesn't keep a rewrite nobody can
                        // publish (and the next attempt doesn't read it as
                        // diverged).
                        await dropAfterFailedPush(rewrite, worktreePath: worktreePath, branch: branch)
                        return .skipped(.pushNotPermitted, detail: String(stderr.prefix(300)))
                    }
                    return .failed("push --force-with-lease rejected: \(stderr.prefix(300))")
                }
                return .failed("push failed")
            }
            return .rebasedAndPushed
        } catch let error as GitError {
            return .failed(error.errorDescription ?? "git error")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Bring the worktree's branch up to date by **merging** `origin/<baseBranch>`
    /// into it, then push without force (CROW-1544). The `merge` counterpart of
    /// `rebaseOntoBase`, for teams that don't allow a reviewed branch's history
    /// to be rewritten: nothing here rebases, resets a pushed commit, or passes
    /// `--force` / `--force-with-lease`.
    ///
    /// Shares every precondition with `rebaseOntoBase` (clean tree, `HEAD` on
    /// `branch`, local branch reconciled with the remote PR head, `.alreadyUpToDate`
    /// when the base is already in), and the same outcomes:
    /// - **Conflicts** run `git merge --abort`, leaving the tree clean and
    ///   `HEAD` where it was, and report `.conflicts` for the agent hand-off.
    /// - **A clean merge** is pushed as a fast-forward of the remote head
    ///   (`mergePushArgs`), so a concurrent push to the PR makes it fail
    ///   instead of being overwritten. Any failed push puts the branch back on
    ///   the head it merged into, so the unpublished merge commit can't make the
    ///   next attempt read the branch as ahead.
    /// - **Fork PRs** go to the fork's URL, never to `origin`, as in
    ///   `rebaseOntoBase`.
    public func mergeBaseIntoBranch(
        worktreePath: String,
        branch: String,
        baseBranch: String,
        head: HeadRemote = .origin
    ) async -> RebaseOutcome {
        let head = await resolvingForkURL(worktreePath: worktreePath, head: head)
        var parked: ParkedLocalSettings?
        let outcome = await mergeBaseIntoBranch(
            worktreePath: worktreePath, branch: branch, baseBranch: baseBranch,
            resolvedHead: head, parked: &parked)
        await restoreLocalSettings(&parked, worktreePath: worktreePath)
        return outcome
    }

    private func mergeBaseIntoBranch(
        worktreePath: String,
        branch: String,
        baseBranch: String,
        resolvedHead head: HeadRemote,
        parked: inout ParkedLocalSettings?
    ) async -> RebaseOutcome {
        do {
            let remoteSha: String
            switch try await prepareBranchForUpdate(
                worktreePath: worktreePath, branch: branch, baseBranch: baseBranch, head: head,
                parked: &parked
            ) {
            case .finished(let outcome): return outcome
            case .ready(let sha): remoteSha = sha
            }

            return try await mergeAndPush(
                worktreePath: worktreePath, branch: branch, baseBranch: baseBranch,
                head: head, remoteSha: remoteSha, parked: &parked)
        } catch let error as GitError {
            return .failed(error.errorDescription ?? "git error")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Merge `origin/<baseBranch>` into a branch `prepareBranchForUpdate` found
    /// ready, and push it without force. `head` must be resolved.
    private func mergeAndPush(
        worktreePath: String,
        branch: String,
        baseBranch: String,
        head: HeadRemote,
        remoteSha: String,
        parked: inout ParkedLocalSettings?
    ) async throws -> RebaseOutcome {
        // A merge leaves an unstaged change alone unless it has to rewrite
        // that file, so only park when the base changes it.
        try await parkLocalSettingsIfNeeded(
            worktreePath: worktreePath, compareRefs: ["HEAD", "origin/\(baseBranch)"],
            requireClean: false, parked: &parked)

        // `--no-edit`: the default "Merge remote-tracking branch …" message,
        // with no editor. `commit.gpgsign=false` for the same reason as the
        // rebase: a signing prompt would hang an unattended merge.
        do {
            _ = try await run([
                "git", "-C", worktreePath, "-c", "commit.gpgsign=false",
                "merge", "--no-edit", "origin/\(baseBranch)",
            ], reflogAction: Self.reflogAction)
        } catch let error as GitError {
            let unmerged = (try? await run([
                "git", "-C", worktreePath, "diff", "--name-only", "--diff-filter=U",
            ])) ?? ""
            // Abort whatever state the merge left (conflicts, or a merge
            // that stopped for another reason) so the tree is clean again.
            _ = try? await run(["git", "-C", worktreePath, "merge", "--abort"])
            guard unmerged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .conflicts
            }
            if case .commandFailed(_, _, let stderr) = error {
                return .failed("merge failed: \(stderr.prefix(300))")
            }
            return .failed("merge failed")
        }

        let merge = await ownRewrite(of: remoteSha, worktreePath: worktreePath)
        do {
            _ = try await runRemote(Self.mergePushArgs(worktreePath: worktreePath, branch: branch, head: head))
        } catch let error as GitError {
            // Drop the merge commit nobody received.
            await dropAfterFailedPush(merge, worktreePath: worktreePath, branch: branch)
            if case .commandFailed(_, _, let stderr) = error {
                if Self.isPushPermissionDenied(stderr: stderr) {
                    return .skipped(.pushNotPermitted, detail: String(stderr.prefix(300)))
                }
                return .failed("push rejected: \(stderr.prefix(300))")
            }
            // Stopped at its limit. If the remote did take it, the branch is
            // now behind its remote head, and the next attempt fast-forwards.
            if error.isTimeout { throw error }
            return .failed("push failed")
        }
        return .mergedAndPushed
    }

    /// Whether a merge commit on this branch, not yet in the base, brought the
    /// base in: `git merge origin/<base>`, or the host's "Update branch".
    private func hasMergedBase(worktreePath: String, baseBranch: String) async throws -> Bool {
        let merges = try await run([
            "git", "-C", worktreePath, "rev-list", "--merges", "--parents", "origin/\(baseBranch)..HEAD",
        ])
        for line in merges.split(whereSeparator: \.isNewline) {
            // "<merge> <first parent> <merged parent>…"
            for merged in line.split(separator: " ").dropFirst(2)
            where (try? await run([
                "git", "-C", worktreePath, "merge-base", "--is-ancestor", String(merged), "origin/\(baseBranch)",
            ])) != nil {
                return true
            }
        }
        return false
    }

    // MARK: - Shared update prelude

    /// What `prepareBranchForUpdate` concluded: stop with an outcome, or go
    /// ahead and update a worktree whose `HEAD` is the remote PR head `remoteSha`.
    private enum UpdatePreparation {
        case finished(RebaseOutcome)
        case ready(remoteSha: String)
    }

    /// The checks `rebaseOntoBase` and `mergeBaseIntoBranch` share, in order:
    /// clean tree, `HEAD` on `branch`, fetch base and head, reconcile the local
    /// branch with the remote head (fast-forward when strictly behind; refuse
    /// when ahead or diverged), and stop with `.alreadyUpToDate` when the base
    /// is already in `HEAD`. `head` must already be resolved by
    /// `resolvingForkURL`. Throws `GitError` for the caller's catch-all.
    private func prepareBranchForUpdate(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote,
        parked: inout ParkedLocalSettings?
    ) async throws -> UpdatePreparation {
        // Refuse to touch a worktree with uncommitted changes — except Crow's
        // own unstaged edit to a tracked `.claude/settings.local.json`
        // (CROW-1785), which is set aside below when the update needs it.
        let status = try await run(["git", "-C", worktreePath, "status", "--porcelain"])
        guard Self.isCleanForUpdate(porcelain: status) else {
            return .finished(.dirtyWorktree)
        }

        // Confirm we're on the branch we intend to rebase.
        let checkedOut = try await run(["git", "-C", worktreePath, "rev-parse", "--abbrev-ref", "HEAD"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard checkedOut == branch else {
            return .finished(.failed("worktree HEAD is '\(checkedOut)', expected '\(branch)'"))
        }

        // Fetch both the base (rebase target) and the branch itself so the
        // remote-tracking ref used for the in-sync check and the
        // `--force-with-lease` baseline reflect the current remote state.
        // `headRef` is `origin/<branch>`, or the Crow-owned ref a fork head
        // was fetched into.
        let headRef: String
        do {
            headRef = try await fetchBaseAndHead(
                worktreePath: worktreePath, branch: branch, baseBranch: baseBranch, head: head)
        } catch let missing as HeadRefMissing {
            return .finished(.skipped(.headRefMissing, detail: missing.description))
        }

        // Reconcile the local branch with the remote PR head before
        // rewriting it. The three ways they can differ need different
        // answers, so classify rather than comparing for equality:
        //
        //   behind   → fast-forward onto the remote head and carry on. The
        //              tree is clean (checked above), so this is loss-free,
        //              and it's the only way the rebase targets the commit
        //              the PR is actually about. Refusing here instead left
        //              a clean-but-stale worktree retrying forever (#889).
        //   ahead    → refuse: force-pushing would publish unpushed work.
        //              (A merge's plain push would publish it too.)
        //   diverged → refuse: force-pushing would revert remote commits,
        //              and a merge's plain push would be rejected.
        var localSha = try await run(["git", "-C", worktreePath, "rev-parse", "HEAD"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteSha = try await run(["git", "-C", worktreePath, "rev-parse", headRef])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // The lease below is only as good as this value. If the PR names a
        // different head than the fork just served, one of them is stale:
        // rewriting either would act on a head nobody asked about.
        if case .fork(_, _, let expectedOid) = head, !expectedOid.isEmpty, expectedOid != remoteSha {
            return .finished(.failed(
                "fork head \(remoteSha.prefix(12)) != PR head \(expectedOid.prefix(12)); not rewriting"))
        }
        if try await takeBackUnsentRewrite(
            worktreePath: worktreePath, branch: branch, localSha: localSha, remoteSha: remoteSha,
            parked: &parked) {
            localSha = remoteSha
        }
        if localSha != remoteSha {
            // `merge-base --is-ancestor` signals via exit code, which `run`
            // surfaces only as a thrown `GitError` — so probe with `try?`.
            let isBehind = (try? await run([
                "git", "-C", worktreePath, "merge-base", "--is-ancestor", "HEAD", headRef,
            ])) != nil
            guard isBehind else {
                let isAhead = (try? await run([
                    "git", "-C", worktreePath, "merge-base", "--is-ancestor", headRef, "HEAD",
                ])) != nil
                return .finished(.outOfSyncWithRemote(isAhead ? .ahead : .diverged))
            }
            // Equality was ruled out above, so this is a strict
            // fast-forward. It can still fail if the remote moved between
            // the fetch and here — report that rather than rebasing (and
            // then force-pushing) from a head we didn't intend.
            //
            // A fast-forward that changes Crow's tracked settings file would
            // stop on it ("would be overwritten"), so set it aside first.
            try await parkLocalSettingsIfNeeded(
                worktreePath: worktreePath, compareRefs: ["HEAD", headRef],
                requireClean: false, parked: &parked)
            do {
                _ = try await run([
                    "git", "-C", worktreePath, "merge", "--ff-only", headRef,
                ])
            } catch let error as GitError {
                if case .commandFailed(_, _, let stderr) = error {
                    return .finished(.failed("fast-forward to \(headRef) failed: \(stderr.prefix(300))"))
                }
                return .finished(.failed("fast-forward to \(headRef) failed"))
            }
        }

        // Nothing to replay: HEAD already contains every commit on the
        // base. Checked *here* — after the fetch and after the
        // fast-forward above — so the comparison is against the real PR
        // head rather than a stale worktree.
        //
        // Without this, a caller that widened its candidate set (#944)
        // would run `git rebase` (reports "up to date", exits 0), then
        // `push --force-with-lease` (reports "Everything up-to-date",
        // exits 0), and get `.rebasedAndPushed` back — a "branch rebased"
        // notification for work that never happened.
        //
        // `merge-base --is-ancestor` rather than a `rev-list` count: no
        // caller needs a magnitude here, it short-circuits, and its `try?`
        // collapse of exit 1 with exit 128 (see the note above) fails in
        // the *safe* direction — a broken ref reads as "not up to date",
        // falls through to the rebase, and surfaces a real `.failed`.
        if (try? await run([
            "git", "-C", worktreePath, "merge-base", "--is-ancestor",
            "origin/\(baseBranch)", "HEAD",
        ])) != nil {
            return .finished(.alreadyUpToDate)
        }
        return .ready(remoteSha: remoteSha)
    }

    /// After a push that never reached the remote (``UnconfirmedPush``), put the
    /// branch back on the remote head it was updated from. Left alone, it reads
    /// as ahead or diverged and waits for a person. Returns whether it did.
    ///
    /// Only when both heads are exactly as that attempt left them, so the commits
    /// dropped are Crow's own: a new commit on either side means somebody has
    /// been here, and the usual rules decide.
    ///
    /// Throws when an edit is in the way. The push then stays on record, for an
    /// attempt that finds the tree clean.
    private func takeBackUnsentRewrite(
        worktreePath: String, branch: String, localSha: String, remoteSha: String,
        parked: inout ParkedLocalSettings?
    ) async throws -> Bool {
        guard let push = unconfirmedPushes[worktreePath] else { return false }
        guard push.to == localSha, push.from == remoteSha else {
            unconfirmedPushes[worktreePath] = nil
            return false
        }
        // Crow's own edit to the settings file would make it refuse.
        try await parkLocalSettingsIfNeeded(
            worktreePath: worktreePath, compareRefs: ["HEAD", remoteSha],
            requireClean: true, parked: &parked)
        let dropped = try await drop(push, worktreePath: worktreePath, branch: branch)
        unconfirmedPushes[worktreePath] = nil
        return dropped
    }

    /// What the reflog calls the steps of Crow's own rebase or merge, in place of
    /// git's `rebase` and `merge`.
    private static let reflogAction = "crow-update"

    /// The rewrite of `from` that Crow has just made, or nil if it isn't only
    /// Crow's. Call it before the push.
    ///
    /// Somebody can commit while the rebase or merge runs, or right after, and
    /// `HEAD` then holds their work too. The reflog has every step `HEAD` took
    /// since `from`, and theirs don't carry ``reflogAction``. With no reflog
    /// there is no telling, so that is nil as well.
    private func ownRewrite(of from: String, worktreePath: String) async -> UnconfirmedPush? {
        let log = (try? await run([
            "git", "-C", worktreePath, "log", "-g", "--no-show-signature", "--format=%H %gs", "HEAD",
        ])) ?? ""
        let entries = log.split(whereSeparator: \.isNewline).map { $0.split(separator: " ", maxSplits: 1) }
        let steps = entries.prefix { $0[0] != from }
        guard let to = steps.first?[0], steps.count < entries.count,
              steps.allSatisfy({ $0.count == 2 && $0[1].hasPrefix(Self.reflogAction) }) else { return nil }
        return UnconfirmedPush(from: from, to: String(to))
    }

    /// ``drop(_:worktreePath:branch:)`` for a push that has just failed. If an
    /// edit is in the way, a later attempt does it.
    private func dropAfterFailedPush(_ push: UnconfirmedPush?, worktreePath: String, branch: String) async {
        guard let push else { return }
        do {
            _ = try await drop(push, worktreePath: worktreePath, branch: branch)
        } catch {
            unconfirmedPushes[worktreePath] = push
        }
    }

    /// Put the branch back on `push.from`, if the worktree is still on `branch`
    /// at exactly the commit Crow made. Otherwise somebody has committed or
    /// switched since, and it does nothing and returns false.
    ///
    /// The tree was clean at the start, but a push or a fetch has run since and
    /// may have taken minutes. So `--keep`: it leaves an edit made since in
    /// place, and throws when the edit is in a file it would change.
    private func drop(_ push: UnconfirmedPush, worktreePath: String, branch: String) async throws -> Bool {
        let now = try await run(["git", "-C", worktreePath, "rev-parse", "HEAD", "--abbrev-ref", "HEAD"])
        guard now.split(whereSeparator: \.isNewline).map(String.init) == [push.to, branch] else { return false }
        _ = try await run(["git", "-C", worktreePath, "reset", "--keep", push.from])
        return true
    }

    // MARK: - Crow's tracked settings file (CROW-1785)

    /// Whether `git status --porcelain` output leaves the worktree clean enough
    /// to update: empty, or nothing but Crow's own unstaged edit to a tracked
    /// `.claude/settings.local.json` (` M`: the index still matches `HEAD`).
    ///
    /// A staged change to that file (`M `, `MM`) still counts as dirty: someone
    /// meant to commit it, so it isn't ours to set aside. Once the launch path
    /// has set the file's `skip-worktree` bit, git doesn't list it at all and
    /// this exception never comes into play; it covers worktrees made before
    /// that, and a bit that a git operation dropped.
    static func isCleanForUpdate(porcelain: String) -> Bool {
        porcelain.split(separator: "\n", omittingEmptySubsequences: true).allSatisfy { line in
            line.trimmingCharacters(in: .whitespaces).isEmpty
                || line == " M \(TrackedLocalSettings.relativePath)"
        }
    }

    /// The mode a restored `.claude/settings.local.json` gets: the one it had
    /// when parked, without any group or other bits and always owner
    /// read-write; 0600 when unknown.
    static func restoredSettingsMode(original: UInt16?) -> UInt16 {
        guard let original else { return 0o600 }
        return (original & 0o700) | 0o600
    }

    /// Set Crow's tracked `.claude/settings.local.json` aside — back to the
    /// committed version, `skip-worktree` bit cleared — when the next step
    /// would otherwise stop on it. A no-op when it's already parked, when the
    /// repo doesn't track the file, and in the usual case where the step
    /// doesn't touch it.
    ///
    /// The step needs it when `requireClean` and the file has a visible
    /// unstaged change (`git rebase` refuses any), or when the file has a local
    /// change or the `skip-worktree` bit (either stops git rewriting it) and
    /// the step will write it: the file differs between any two of
    /// `compareRefs`, or a commit in `replayedRange` (the commits a rebase
    /// picks) touches it. Comparing tips alone isn't enough for a rebase: a
    /// pick writes the file even when the branch's commits net out to no
    /// change. A merge or fast-forward only writes the end state, so the tips
    /// are enough there. Parking
    /// replaces the file the running agent reads for the few seconds the
    /// update takes, so it is kept to the cases that need it.
    ///
    /// `parked` is filled in before anything changes, so a failure partway
    /// still leaves `restoreLocalSettings` enough to put the file back.
    private func parkLocalSettingsIfNeeded(
        worktreePath: String, compareRefs: [String], replayedRange: String? = nil,
        requireClean: Bool, parked: inout ParkedLocalSettings?
    ) async throws {
        guard parked == nil else { return }
        let path = TrackedLocalSettings.relativePath
        let tagLine = try await run(["git", "-C", worktreePath, "ls-files", "-v", "--", path])
        guard let tag = tagLine.first else { return }  // not tracked
        let skipWorktree = TrackedLocalSettings.isSkipWorktreeTag(tag)

        let fileURL = URL(fileURLWithPath: worktreePath).appendingPathComponent(path)
        let contents = FileManager.default.contents(atPath: fileURL.path)
        let indexBlob = try await run(["git", "-C", worktreePath, "rev-parse", ":0:\(path)"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let worktreeBlob: String? = contents == nil ? nil
            : try await run(["git", "-C", worktreePath, "hash-object", "--", path])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        let modified = worktreeBlob != indexBlob
        guard modified || skipWorktree else { return }

        // `git rebase`'s clean-tree check skips a `skip-worktree` entry, so a
        // hidden edit only gets in the way when the step rewrites the file.
        var needed = requireClean && modified && !skipWorktree
        if !needed {
            var blobs: Set<String> = []
            for ref in compareRefs {
                // A ref whose tree lacks the file reads as "" — still a difference.
                let blob = (try? await run(["git", "-C", worktreePath, "rev-parse", "\(ref):\(path)"]))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                blobs.insert(blob)
            }
            needed = blobs.count > 1
        }
        if !needed, let replayedRange {
            // A rebase writes the file at every replayed commit that touches
            // it, even when those commits net out to no change. Failing to
            // answer reads as "touches it": parking is the safe direction.
            let touching = (try? await run([
                "git", "-C", worktreePath, "rev-list", "-1", replayedRange, "--", path,
            ]))?.trimmingCharacters(in: .whitespacesAndNewlines)
            needed = touching.map { !$0.isEmpty } ?? true
        }
        guard needed else { return }

        let mode = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.posixPermissions]
            as? NSNumber
        parked = ParkedLocalSettings(
            contents: contents, mode: mode?.uint16Value, modified: modified,
            wasSkipWorktree: skipWorktree)
        if skipWorktree {
            _ = try await run(["git", "-C", worktreePath, "update-index", "--no-skip-worktree", "--", path])
        }
        if modified {
            _ = try await run(["git", "-C", worktreePath, "checkout", "--", path])
        }
    }

    /// Put a parked `.claude/settings.local.json` back as it was: Crow's bytes
    /// (or no file, if there was none) when it had changed them, and the
    /// `skip-worktree` bit if it was set. An unmodified file keeps whatever
    /// version the update checked out. The update may have changed the committed version or dropped the
    /// file from the index; setting the bit on an untracked path fails, which
    /// is fine, since an untracked file needs no hiding from `git add -A` when
    /// it's ignored, and the next launch re-checks it. Best effort, never throws.
    private func restoreLocalSettings(_ parked: inout ParkedLocalSettings?, worktreePath: String) async {
        guard let saved = parked else { return }
        parked = nil
        let path = TrackedLocalSettings.relativePath
        let fileURL = URL(fileURLWithPath: worktreePath).appendingPathComponent(path)
        if !saved.modified {
            // Nothing of Crow's to put back.
        } else if let contents = saved.contents {
            // Crow's bytes can carry the gateway key, and the `git checkout --`
            // that parked them recreated the file at git's 0644. Set the mode
            // *before* writing, so the key is never group- or world-readable:
            // the original mode, narrowed to owner-only (Crow writes this file
            // 0600 whenever it holds the gateway `env`).
            let mode = Self.restoredSettingsMode(original: saved.mode)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: NSNumber(value: mode)], ofItemAtPath: fileURL.path)
                try? contents.write(to: fileURL)
            } else {
                try? FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(
                    atPath: fileURL.path, contents: contents,
                    attributes: [.posixPermissions: NSNumber(value: mode)])
            }
        } else {
            try? FileManager.default.removeItem(at: fileURL)
        }
        if saved.wasSkipWorktree {
            _ = try? await run(["git", "-C", worktreePath, "update-index", "--skip-worktree", "--", path])
        }
    }

    // MARK: - Fork heads (#1590)

    /// Where a fork head is fetched to. Under `refs/crow/`, not
    /// `refs/remotes/`, so it never looks like a remote the user configured,
    /// and a `git fetch --prune` of a real remote can't delete it.
    public static func forkHeadRef(branch: String) -> String {
        "refs/crow/fork-heads/\(branch)"
    }

    /// The `git push` argv for publishing a rebased head.
    ///
    /// Same-repo heads keep today's push byte-for-byte. A fork head is pushed
    /// by URL, and a URL has no remote-tracking ref for a bare
    /// `--force-with-lease` to compare against — git would fall back to "no
    /// expectation" and the lease would protect nothing — so the expected
    /// value is spelled out: the head we fetched and rebased from.
    static func pushArgs(
        worktreePath: String, branch: String, head: HeadRemote, leaseOid: String
    ) -> [String] {
        switch head {
        case .origin:
            return ["git", "-C", worktreePath, "push", "--force-with-lease", "origin", branch]
        case .fork(let url, _, _):
            return [
                "git", "-C", worktreePath, "push",
                "--force-with-lease=refs/heads/\(branch):\(leaseOid)",
                url, "HEAD:refs/heads/\(branch)",
            ]
        }
    }

    /// The `git push` argv for publishing a merge (CROW-1544). Never forced:
    /// the merge commit's parent is the remote head, so this is a fast-forward,
    /// and if the PR branch moved meanwhile the remote rejects it rather than
    /// losing anyone's commits. A fork head goes to the fork's URL, as in
    /// `pushArgs`.
    static func mergePushArgs(worktreePath: String, branch: String, head: HeadRemote) -> [String] {
        switch head {
        case .origin:
            return ["git", "-C", worktreePath, "push", "origin", "HEAD:refs/heads/\(branch)"]
        case .fork(let url, _, _):
            return ["git", "-C", worktreePath, "push", url, "HEAD:refs/heads/\(branch)"]
        }
    }

    /// Whether a rejected push was refused for permissions — not ours to
    /// write — rather than for a lease, a hook or the network.
    ///
    /// Only the host's own "not yours to write" wording matches: GitHub's
    /// `Permission to <repo> denied to <user>` and GitLab's `You are not
    /// allowed to push`. A bare HTTP 403 is deliberately *not* a match —
    /// GitHub also answers 403 for SAML SSO that needs re-authorizing, which
    /// the operator can fix — and neither is `Permission denied (publickey)`,
    /// SSH authentication failing. Those stay `.failed`, keeping the ordinary
    /// retry and, if they persist, the stuck notification.
    static func isPushPermissionDenied(stderr: String) -> Bool {
        let s = stderr.lowercased()
        if s.contains("permission denied (publickey") { return false }
        return (s.contains("permission to ") && s.contains(" denied"))
            || s.contains("you are not allowed to push")
    }

    /// The URL to reach a fork through, in the same transport `origin` uses.
    ///
    /// GitHub reports a fork's web URL (`https://host/owner/fork`), which git
    /// can fetch from, but a worktree whose `origin` is SSH typically has no
    /// HTTPS credentials — so a push there would fail on auth. When `origin`
    /// is SSH on the same host, the fork is addressed over SSH too. Anything
    /// else (HTTPS, a local path, another host) uses the web URL as given:
    /// HTTPS origins are never rewritten, so credentials embedded in one can't
    /// be copied into a URL that ends up in the automation log.
    public static func forkURL(
        originURL: String, headRepoURL: String, headRepoNameWithOwner: String
    ) -> String {
        let origin = originURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !headRepoNameWithOwner.isEmpty,
              let headHost = URLComponents(string: headRepoURL)?.host?.lowercased(),
              !headHost.isEmpty else { return headRepoURL }
        let suffix = origin.hasSuffix(".git") ? ".git" : ""

        // scp-like `[user@]host:owner/name` — no scheme, and no slash before
        // the colon (which would make it a local path).
        if !origin.contains("://"), let colon = origin.firstIndex(of: ":") {
            let hostPart = origin[..<colon]
            guard !hostPart.contains("/") else { return headRepoURL }
            let host = (hostPart.split(separator: "@").last.map(String.init) ?? "").lowercased()
            guard host == headHost else { return headRepoURL }
            return "\(hostPart):\(headRepoNameWithOwner)\(suffix)"
        }

        guard var comps = URLComponents(string: origin),
              comps.scheme?.lowercased() == "ssh",
              comps.host?.lowercased() == headHost else { return headRepoURL }
        comps.path = "/\(headRepoNameWithOwner)\(suffix)"
        comps.query = nil
        comps.fragment = nil
        return comps.string ?? headRepoURL
    }

    /// `head` with a fork's URL replaced by the one to actually use, per
    /// `forkURL(originURL:headRepoURL:headRepoNameWithOwner:)`. Resolved once
    /// per operation so the fetch and the push go to the same URL: an SSH-only
    /// worktree that fetched over SSH must not then push over HTTPS.
    private func resolvingForkURL(worktreePath: String, head: HeadRemote) async -> HeadRemote {
        guard case .fork(let url, let nameWithOwner, let expectedOid) = head else { return head }
        // The URL as configured, not `remote get-url`, which expands
        // `url.<base>.insteadOf`: the transport to match is the one the user
        // wrote, and git applies the same rewrite to the fork URL anyway.
        let originURL = (try? await run(["git", "-C", worktreePath, "config", "--get", "remote.origin.url"])) ?? ""
        return .fork(
            url: Self.forkURL(originURL: originURL, headRepoURL: url, headRepoNameWithOwner: nameWithOwner),
            nameWithOwner: nameWithOwner, expectedOid: expectedOid)
    }

    /// Fetch `origin/<baseBranch>` and the PR head, returning the ref that now
    /// names the head: `origin/<branch>` for a same-repo PR, or
    /// `forkHeadRef(branch:)` for a fork. A fork's URL must already be
    /// resolved by `resolvingForkURL`.
    ///
    /// When the head fetch fails, asks the remote whether the branch exists at
    /// all (`ls-remote --exit-code` exits 2 for "no matching ref"), and throws
    /// `HeadRefMissing` if it doesn't. Every other failure — network, auth, a
    /// missing base — rethrows git's own error so callers keep retrying it.
    /// A fetch stopped at its limit isn't followed by that question: the same
    /// remote would only be waited for again.
    private func fetchBaseAndHead(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async throws -> String {
        switch head {
        case .origin:
            do {
                _ = try await runRemote(["git", "-C", worktreePath, "fetch", "origin", baseBranch, branch])
            } catch let error as GitError where !error.isTimeout {
                try await throwIfHeadMissing(
                    worktreePath: worktreePath, remote: "origin", label: "origin", branch: branch)
                throw error
            }
            return "origin/\(branch)"
        case .fork(let fetchURL, let nameWithOwner, _):
            _ = try await runRemote(["git", "-C", worktreePath, "fetch", "origin", baseBranch])
            let ref = Self.forkHeadRef(branch: branch)
            do {
                _ = try await runRemote([
                    "git", "-C", worktreePath, "fetch", "--no-tags", fetchURL,
                    "+refs/heads/\(branch):\(ref)",
                ])
            } catch let error as GitError where !error.isTimeout {
                try await throwIfHeadMissing(
                    worktreePath: worktreePath, remote: fetchURL,
                    label: nameWithOwner.isEmpty ? fetchURL : nameWithOwner, branch: branch)
                throw error
            }
            return ref
        }
    }

    private func throwIfHeadMissing(
        worktreePath: String, remote: String, label: String, branch: String
    ) async throws {
        do {
            _ = try await runRemote([
                "git", "-C", worktreePath, "ls-remote", "--exit-code", remote, "refs/heads/\(branch)",
            ])
        } catch GitError.commandFailed(_, let exitCode, _) where exitCode == 2 {
            throw HeadRefMissing(branch: branch, remote: label)
        } catch {
            // Can't tell (network, auth): let the original fetch error stand.
        }
    }

    // MARK: - Private Helpers

    /// Resolve the default branch for the remote (e.g. main, master).
    private func resolveDefaultBranch(repoPath: String) async throws -> String {
        let ref = try await run(["git", "-C", repoPath, "symbolic-ref", "refs/remotes/origin/HEAD"])
        let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        // refs/remotes/origin/main → main
        if let lastSlash = trimmed.lastIndex(of: "/") {
            return String(trimmed[trimmed.index(after: lastSlash)...])
        }
        throw GitError.noDefaultBranch(remote: "origin")
    }

    /// Attempt to create a worktree; retry once if the branch already exists locally.
    private func createWorktreeWithRetry(
        repoPath: String, worktreePath: String, args: [String], branch: String
    ) async throws {
        do {
            _ = try await run(args)
        } catch let error as GitError {
            guard case .commandFailed(_, _, let stderr) = error,
                  stderr.contains("already exists") else {
                throw error
            }
            // Delete the conflicting local branch and retry once
            _ = try await run(["git", "-C", repoPath, "branch", "-D", branch])
            _ = try await run(args)
        }
        // Only what git made here: after a failure, `worktreePath` can be
        // somebody's checkout that was in the way.
        FreshGitIndex.settleSoon(checkout: worktreePath)
    }

    /// Run a git command that talks to a remote (`git -C <path> <verb> …`), and
    /// stop it once it has been silent for its limit. Everything local goes
    /// through `run`, which never stops anything: a rebase or a checkout ended
    /// halfway would leave the worktree half done.
    ///
    /// Stopping a fetch keeps nothing of it, and git removes its own temporary
    /// files and locks on SIGTERM, so the next one starts clean.
    private func runRemote(_ args: [String]) async throws -> String {
        var args = args
        let verb = args[3]
        // Without a terminal git prints progress only when asked. `ls-remote`
        // has none and is over in one round trip.
        if verb != "ls-remote" { args.insert("--progress", at: 4) }
        let limits = limits()
        return try await run(args, silenceLimit: verb == "push" ? limits.push : limits.fetch)
    }

    /// Run a git command, returning stdout on success.
    /// `discardingOutput` sends stdout to `/dev/null` and returns `""`, for a
    /// command whose exit code is the answer.
    private func run(
        _ args: [String], discardingOutput: Bool = false, silenceLimit: TimeInterval? = nil,
        reflogAction: String? = nil
    ) async throws -> String {
        var environment = environment ?? ShellEnvironment.shared.env
        if let reflogAction { environment["GIT_REFLOG_ACTION"] = reflogAction }
        let output = try GitProcess.run(
            args, environment: environment,
            discardingStdout: discardingOutput, silenceLimit: silenceLimit)
        switch output.end {
        case .exited(0):
            return String(data: output.stdout, encoding: .utf8) ?? ""
        case .exited(let code):
            throw GitError.commandFailed(
                command: args.joined(separator: " "), exitCode: code,
                stderr: GitProcess.withoutProgress(String(data: output.stderr, encoding: .utf8) ?? ""))
        case .stalled:
            throw GitError.timedOut(verb: args[3], path: args[2], seconds: Int(silenceLimit ?? 0))
        }
    }
}

/// One ``GitManager`` per clone, made on first use.
private final class ManagersByClone: @unchecked Sendable {
    private let lock = NSLock()
    private var managers: [String: GitManager] = [:]

    func manager(for clone: String, make: () -> GitManager) -> GitManager {
        lock.lock()
        defer { lock.unlock() }
        if let manager = managers[clone] { return manager }
        let manager = make()
        managers[clone] = manager
        return manager
    }
}

/// Runs an actor on a dispatch queue of its own, so it may block.
private final class BlockingExecutor: SerialExecutor {
    private let queue = DispatchQueue(label: "crow.git-manager")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedSerialExecutor()) }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        UnownedSerialExecutor(ordinary: self)
    }
}

/// Result of `GitManager.rebaseOntoBase` and `GitManager.mergeBaseIntoBranch`.
/// Distinguishes the outcomes the caller must handle differently: a clean
/// rebase or merge that was pushed, conflicts
/// that need delegation to a Claude session, a dirty worktree to retry later,
/// and any other failure to log.
public enum RebaseOutcome: Sendable, Equatable {
    /// Rebase applied cleanly and the branch was force-pushed.
    case rebasedAndPushed
    /// `mergeBaseIntoBranch` merged the base in cleanly and pushed without
    /// force, or the host's "Update branch" did the same server-side
    /// (CROW-1544). History was not rewritten.
    case mergedAndPushed
    /// The branch already contained every commit on `origin/<base>`: nothing was
    /// rewritten and nothing was pushed. Distinct from `.rebasedAndPushed` so a
    /// caller doesn't announce a rebase that didn't happen (#944).
    case alreadyUpToDate
    /// Rebase hit conflicts; the rebase was aborted (tree is clean again) and
    /// resolution should be delegated to a Claude session.
    case conflicts
    /// The worktree had uncommitted changes; nothing was touched. Transient —
    /// retry once the tree is clean.
    case dirtyWorktree
    /// The local branch can't be safely force-pushed: it is ahead of, or has
    /// diverged from, the remote PR head. Nothing was touched, since a rebase +
    /// force-push would either publish unpushed work or revert remote commits.
    /// Transient — retry once the branch is back in sync. A branch that is
    /// merely *behind* is fast-forwarded instead of reported here (#889).
    case outOfSyncWithRemote(RemoteDivergence)
    /// Nothing was touched, and retrying can't change that: the head branch
    /// doesn't exist on its remote, or the remote refused the push for
    /// permissions (#1590). Callers log it once and leave the PR alone rather
    /// than spending the retry budget and announcing the PR as stuck.
    case skipped(RebaseSkipReason, detail: String)
    /// Any other failure (branch mismatch, fetch error, rejected push, …).
    case failed(String)
}

/// Crow's tracked `.claude/settings.local.json` as it was before
/// `GitManager` set it aside for an update (CROW-1785).
struct ParkedLocalSettings: Sendable, Equatable {
    /// The file's bytes; `nil` when it didn't exist.
    let contents: Data?
    /// The file's permission bits; `nil` when it didn't exist or couldn't be read.
    let mode: UInt16?
    /// Whether those bytes differed from the committed version (so parking
    /// replaced them, and restoring writes them back).
    let modified: Bool
    /// Whether the index entry had its `skip-worktree` bit set.
    let wasSkipWorktree: Bool
}

/// Why `rebaseOntoBase` left a PR alone without it being a failure. Raw values
/// are grep-stable — they are written verbatim to the automation log.
public enum RebaseSkipReason: String, Sendable, Equatable {
    /// The head branch isn't on the remote that should hold it.
    case headRefMissing = "head-ref-missing"
    /// The head's remote refused our push for permissions.
    case pushNotPermitted = "push-not-permitted"
}

/// Where a PR's head branch lives, so the auto-rebase fetch and push go to the
/// right repository (#1590).
public enum HeadRemote: Sendable, Equatable {
    /// A same-repository PR: the head is a branch on `origin`.
    case origin
    /// A fork PR. `url` is the head repository's URL (GitHub's
    /// `headRepository.url`), `nameWithOwner` its `owner/name`, and
    /// `expectedOid` the head commit the PR reports (`""` when unknown).
    case fork(url: String, nameWithOwner: String, expectedOid: String)
}

/// The head branch doesn't exist on its remote (`ls-remote --exit-code` said
/// so), as opposed to the remote being unreachable.
struct HeadRefMissing: Error, CustomStringConvertible {
    let branch: String
    let remote: String
    var description: String { "branch '\(branch)' not found on \(remote)" }
}

/// Why a local branch can't be safely force-pushed onto its remote. Raw values
/// are grep-stable — they are written verbatim to the automation log (#889).
public enum RemoteDivergence: String, Sendable, Equatable {
    /// Local has commits `origin/<branch>` doesn't — force-pushing would
    /// publish committed-but-unpushed work.
    case ahead
    /// Both sides have commits the other doesn't — force-pushing would revert
    /// the remote's.
    case diverged
}

/// Result of `GitManager.behindBase` — how far the PR head trails its base.
public enum BaseBehindState: Sendable, Equatable {
    /// `origin/<branch>` already contains every commit on `origin/<base>`. A
    /// rebase would be a provable no-op.
    case upToDate
    /// The PR head is missing this many (>0) commits that are on the base.
    case behind(Int)
    /// The probe couldn't be completed — fetch failed (network, auth), output
    /// unparseable.
    ///
    /// Callers **must** fall through to a full `rebaseOntoBase` rather than
    /// treating this as `.upToDate`: silently skipping is the one way this
    /// optimization can drop real work, and `rebaseOntoBase` re-runs the same
    /// commands and reports a proper `.failed` with git's own message.
    case unknown(String)
    /// The remote stopped answering and the fetch was stopped. Unlike
    /// `.unknown`, don't fall through to a rebase now: it starts with the same
    /// fetch and would wait out the same limit again.
    case timedOut(String)
    /// The head branch doesn't exist on the remote that should hold it (for a
    /// fork PR, the fork). Unlike `.unknown`, a rebase can't do better — it
    /// would run the same fetch — so callers skip rather than fall through.
    case headUnavailable(String)
}

/// Result of `GitManager.mergeConflictsWithBase` (crow#1972).
public enum BaseConflictState: Sendable, Equatable {
    /// The base merges into the PR head without conflicts.
    case clean
    case conflicts
    /// git couldn't say. Never read this as `.clean`: a conflict would be
    /// left alone.
    case unknown(String)
}

/// Result of `GitManager.baseBehindSince` (crow#1811).
public enum BaseBehindSince: Sendable, Equatable {
    /// The head has every commit on the base's first-parent line.
    case notBehind
    /// The oldest base commit the head lacks was committed at this date.
    case since(Date)
    /// git failed or printed something unexpected. Callers treat it as "no
    /// answer", never as old.
    case unknown(String)
}

public struct RepoInfo: Sendable {
    public let name: String
    public let path: String
    public let workspace: String
    public let provider: String
    public let cli: String
    public let host: String?
}

public enum GitError: Error, LocalizedError {
    case commandFailed(command: String, exitCode: Int32, stderr: String)
    case branchAlreadyExists(String)
    case noDefaultBranch(remote: String)
    /// A command that talks to a remote printed nothing for `seconds` and was stopped.
    case timedOut(verb: String, path: String, seconds: Int)

    var isTimeout: Bool {
        if case .timedOut = self { return true }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case .commandFailed(let command, let exitCode, let stderr):
            return "Git command failed (\(exitCode)): \(command)\n\(stderr)"
        case .branchAlreadyExists(let branch):
            return "Branch '\(branch)' already exists"
        case .noDefaultBranch(let remote):
            return "Could not determine default branch for remote '\(remote)'"
        case .timedOut(let verb, let path, let seconds):
            return "git \(verb) got no answer for \(seconds) s in \(path), so Crow stopped it. "
                + "The connection was probably dropped; check that the remote is reachable."
        }
    }
}
