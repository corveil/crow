import Foundation
import CrowCore
import CrowPersistence

// MARK: - A review clone that takes what this machine already has
//
// Downloading the whole repo for each review is the longest wait of starting
// one. Most of it is usually here already, in the operator's own clone.
//
// git still asks GitHub for the branches and downloads what the local clone
// lacks, so the review is of what GitHub has, however stale that clone is.
// `--dissociate` then copies the borrowed objects in, and only those the
// review clone's own branches reach. Unpushed commits, stashes, config and
// hooks stay behind, and the operator's clone can be deleted afterwards.
//
// A download is hashed as it arrives, and this copy isn't. Agents write to the
// operator's clone too, so the copy is hashed before anyone reviews from it.
extension ReviewSessionController {
    /// Clone `repoSlug` and check out the PR's `branch`, or the default branch
    /// when it isn't in the repo (a fork's PR).
    ///
    /// The files are written once. git's own checkout of the default branch,
    /// then ours of the PR's, made it read every file it had just written
    /// again, because a file as new as the index may have changed since.
    ///
    /// The clone is made in a folder of its own and moved to `clonePath` when
    /// it is whole. So what is at `clonePath` is never half a clone, and a
    /// failed attempt deletes only what it made itself. Another attempt can be
    /// at work on the same PR: after the kickoff's time limit the next one
    /// starts while the first's git is still stopping, and a git that outlives
    /// a crash of crowd goes on. Either deletes its folder when it fails.
    nonisolated static func cloneForReview(
        repoSlug: String, branch: String, clonePath: String, devRoot: String, env: [String: String], gh: String
    ) async throws {
        let fm = FileManager.default
        let folder = (clonePath as NSString).deletingLastPathComponent
        removeAbandonedClones(in: folder)
        let making = "\(folder)/\(unfinishedClonePrefix)\((clonePath as NSString).lastPathComponent)-\(UUID().uuidString)"
        // Gone already when all went well.
        defer { try? fm.removeItem(atPath: making) }

        try await cloneWithoutFiles(repoSlug: repoSlug, clonePath: making, devRoot: devRoot, env: env, gh: gh)
        do {
            _ = try await SessionService.runShellAsync(env: env, args: ["git", "-C", making, "checkout", branch])
        } catch {
            try Task.checkCancellation()
            _ = try await SessionService.runShellAsync(env: env, args: ["git", "-C", making, "reset", "--hard"])
        }
        try Task.checkCancellation()
        // An agent still running in a clone that was removed under it may have
        // put its `.claude/` back since the kickoff looked (crow#1863).
        try clearLeftoverCloneFolder(clonePath: clonePath)
        try fm.moveItem(atPath: making, toPath: clonePath)
    }

    /// What the folder of a clone still being made starts with.
    nonisolated static let unfinishedClonePrefix = ".cloning-"

    /// Remove the clones that a crash or a power cut stopped part way. A
    /// kickoff ends after 15 minutes, so nothing is at work in a folder that
    /// hasn't changed for a day.
    private nonisolated static func removeAbandonedClones(in folder: String) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: folder)) ?? [] where name.hasPrefix(unfinishedClonePrefix) {
            let path = "\(folder)/\(name)"
            guard let changed = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  Date().timeIntervalSince(changed) > 24 * 60 * 60 else { continue }
            CrowLog.info("[SessionService] Removing abandoned clone \(path)")
            try? fm.removeItem(atPath: path)
        }
    }

    /// `gh repo clone`, borrowing from a workspace's clone when there is one.
    /// When that fails, for whatever reason, clone without it.
    private nonisolated static func cloneWithoutFiles(
        repoSlug: String, clonePath: String, devRoot: String, env: [String: String], gh: String
    ) async throws {
        let clone = [gh, "repo", "clone", repoSlug, clonePath, "--", "--no-checkout"]
        try Task.checkCancellation()
        if let config = ConfigStore.loadConfig(devRoot: devRoot),
           let lender = lendingClone(ofGitHubRepo: repoSlug, config: config, devRoot: devRoot) {
            do {
                _ = try await SessionService.runShellAsync(
                    env: borrowingEnvironment(env),
                    args: clone + ["--reference-if-able", lender, "--dissociate"])
                _ = try await SessionService.runShellAsync(
                    env: env, args: ["git", "verify-pack"] + packIndexes(clonePath))
                try Task.checkCancellation()
                CrowLog.info("[SessionService] Cloned \(repoSlug) with objects from \(lender)")
                return
            } catch {
                // git removes what it made unless it was killed, and never a
                // copy that failed the hashing. The folder is this attempt's
                // own, so nothing else is in it.
                try? FileManager.default.removeItem(atPath: clonePath)
                if error is CancellationError { throw error }
                CrowLog.info(
                    "[SessionService] Cloning \(repoSlug) with objects from \(lender) failed, cloning without: "
                        + error.localizedDescription)
            }
        }
        _ = try await SessionService.runShellAsync(env: env, args: clone)
        try Task.checkCancellation()
    }

    /// The clone of GitHub's `slug` to borrow from: in the workspace that
    /// claims the repo, else in any other. Its `origin` must be that repo on
    /// github.com; a folder's name says nothing. Only workspace folders are
    /// looked in, so another review's clone is never used.
    nonisolated static func lendingClone(ofGitHubRepo slug: String, config: AppConfig, devRoot: String) -> String? {
        let origin = StartWorkRemote(host: "github.com", slug: slug.lowercased())
        let claimed = config.workspace(forRepoSlug: slug)
        let others = config.workspaces.filter { $0.id != claimed?.id }
        for workspace in [claimed].compactMap({ $0 }) + others {
            let clones = StartWorkCloneScan.scan("\(devRoot)/\(workspace.name)")
                .filter { $0.isUsable && $0.remote == origin }
                .compactMap { StartWorkPlacement.underDevRoot($0, devRoot: devRoot) }
                .filter { !$0.path.hasPrefix(DevRootLayout.reviewsDir(devRoot: devRoot) + "/") }
                .filter { isComplete($0.path) && isWorthBorrowing(from: $0.path) }
            if let clone = StartWorkPlacement.preferringFolder(clones).first { return clone.path }
        }
        return nil
    }

    private nonisolated static func packIndexes(_ clone: String) -> [String] {
        let folder = "\(clone)/.git/objects/pack"
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .filter { $0.hasSuffix(".idx") }.map { "\(folder)/\($0)" }
    }

    /// Whether a clone has all its objects: not a shallow one, which git won't
    /// borrow from, nor a partial one (`--filter`), which git starts to borrow
    /// from and then fails.
    private nonisolated static func isComplete(_ clone: String) -> Bool {
        guard !FileManager.default.fileExists(atPath: "\(clone)/.git/shallow"),
              let config = try? String(contentsOfFile: "\(clone)/.git/config", encoding: .utf8).lowercased()
        else { return false }
        return !config.contains("promisor") && !config.contains("partialclone")
    }

    /// Whether borrowing from a clone beats downloading. What is in its packs
    /// is copied in one go. Each object that isn't packed is a file to open: 1
    /// to 12 ms on a Mac whose virus scanner looks at each, counted here as
    /// 20 KB of download. A small repo, or a clone of mostly unpacked objects,
    /// is downloaded as before.
    nonisolated static func isWorthBorrowing(packedBytes: Int, looseObjects: Int) -> Bool {
        packedBytes - looseObjects * 20_000 >= 2_000_000
    }

    private nonisolated static func isWorthBorrowing(from clone: String) -> Bool {
        let fm = FileManager.default
        let objects = "\(clone)/.git/objects"
        func names(_ dir: String) -> [String] { (try? fm.contentsOfDirectory(atPath: dir)) ?? [] }
        let packed = names("\(objects)/pack").filter { $0.hasSuffix(".pack") }.reduce(0) { total, name in
            let size = (try? fm.attributesOfItem(atPath: "\(objects)/pack/\(name)"))?[.size] as? NSNumber
            return total + (size?.intValue ?? 0)
        }
        // `objects/17/…` and the like, one folder per first byte.
        let loose = names(objects).filter { $0.count == 2 }.reduce(0) { $0 + names("\(objects)/\($1)").count }
        return isWorthBorrowing(packedBytes: packed, looseObjects: loose)
    }

    /// `env` with `pack.window=0` for the git under it. Copying the borrowed
    /// objects then keeps them as they are packed, instead of looking for a
    /// smaller form, which doubles the work when the local clone has many
    /// packs. As a variable, because `git clone -c` would save it in the clone.
    nonisolated static func borrowingEnvironment(_ env: [String: String]) -> [String: String] {
        var env = env
        let count = env["GIT_CONFIG_COUNT"].flatMap(Int.init) ?? 0
        env["GIT_CONFIG_COUNT"] = String(count + 1)
        env["GIT_CONFIG_KEY_\(count)"] = "pack.window"
        env["GIT_CONFIG_VALUE_\(count)"] = "0"
        return env
    }
}
