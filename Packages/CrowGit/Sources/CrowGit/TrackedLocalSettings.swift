import Foundation
import CrowCore

/// Keeps Crow's per-session `.claude/settings.local.json` out of git in a repo
/// that tracks that file (CROW-1785).
///
/// Crow writes hooks, `CROW_SESSION_ID`, gateway headers and attribution into
/// that file in every worktree. Most repos ignore it. A repo that tracks it gets
/// three problems: the file shows as modified, so auto-rebase refuses the
/// "dirty" worktree on every PR; an agent's `git add -A` or `git commit -a` can
/// commit the gateway key; and a committed copy hands every later worktree a
/// dead `Crow-Session` id.
///
/// The fix is git's `skip-worktree` bit on that one index entry. With it set,
/// `git status` doesn't list the file, `git add -A` / `commit -a` leave it
/// alone, and an explicit `git add` (even `-f`) is refused. The bit lives in
/// the worktree's own index, so it never reaches the remote or other clones.
///
/// What the bit doesn't do: a checkout, rebase or `reset --hard` that has to
/// change the file stops with "would be overwritten". `GitManager` sets the
/// file aside around its own rebase and merge for that (see
/// `GitManager.parkLocalSettingsIfNeeded`).
public enum TrackedLocalSettings {
    /// The file Crow manages, relative to the worktree root.
    public static let relativePath = ".claude/settings.local.json"

    /// What `protect` found and did.
    public enum Status: Equatable, Sendable {
        /// The repo doesn't track the file: nothing to do. This is the usual case.
        case notTracked
        /// The repo tracks the file, and its `skip-worktree` bit is set (`newlySet`
        /// when this call set it).
        case protected(newlySet: Bool)
        /// The repo tracks the file, but setting the bit failed (an `index.lock`
        /// held by a concurrent git, say). The next launch retries.
        case trackedButUnprotected(String)
        /// Git couldn't say whether the repo tracks the file (not a checkout yet,
        /// git missing). The next launch retries.
        case failed(String)

        /// Whether the repo tracks the file, so the operator should be told.
        public var isTracked: Bool {
            switch self {
            case .protected, .trackedButUnprotected: return true
            case .notTracked, .failed: return false
            }
        }
    }

    /// How to fix a repo that tracks the file, shared by both warnings.
    static let repoFix =
        "To fix the repo itself: move the shared settings into .claude/settings.json, "
        + "run `git rm --cached .claude/settings.local.json`, and add .claude/settings.local.json "
        + "to .gitignore."

    /// What to tell the operator about `status`, or `nil` when there's nothing
    /// to say. Returned by `crow add-worktree` as `warning`.
    public static func warning(for status: Status) -> String? {
        let tracks = "This repo tracks .claude/settings.local.json, the file Crow writes each "
            + "session's hooks, session id and gateway headers into. "
        switch status {
        case .notTracked, .failed:
            return nil
        case .protected:
            return tracks + "Crow has hidden its changes from git in this worktree "
                + "(git update-index --skip-worktree), so they won't block auto-rebase or be "
                + "committed. " + repoFix
        case .trackedButUnprotected:
            return tracks + "Crow could not hide its changes from git in this worktree, so "
                + "`git add -A` could commit them; it retries when the agent launches. " + repoFix
        }
    }

    /// The `git ls-files -v` tag for `relativePath`, or `nil` when the repo
    /// doesn't track it. `S` (or `s`) means the `skip-worktree` bit is set.
    ///
    /// Returns `.failure` when git itself failed, so a broken checkout isn't
    /// mistaken for "not tracked".
    static func indexTag(worktreePath: String) -> Result<Character?, GitCommandError> {
        switch runGit(["-C", worktreePath, "ls-files", "-v", "--", relativePath]) {
        case .failure(let error): return .failure(error)
        case .success(let out):
            let line = out.split(separator: "\n").first.map(String.init) ?? ""
            return .success(line.first)
        }
    }

    /// Whether an `ls-files -v` tag marks the `skip-worktree` bit.
    static func isSkipWorktreeTag(_ tag: Character) -> Bool {
        tag == "S" || tag == "s"
    }

    /// Set the `skip-worktree` bit on `relativePath` in this worktree when the
    /// repo tracks the file. Idempotent and cheap (one `ls-files`, plus one
    /// `update-index` the first time). Synchronous: call it off the main actor.
    public static func protect(worktreePath: String) -> Status {
        switch indexTag(worktreePath: worktreePath) {
        case .failure(let error):
            return .failed(error.description)
        case .success(nil):
            return .notTracked
        case .success(let tag?):
            if isSkipWorktreeTag(tag) { return .protected(newlySet: false) }
            switch runGit(["-C", worktreePath, "update-index", "--skip-worktree", "--", relativePath]) {
            case .success: return .protected(newlySet: true)
            case .failure(let error): return .trackedButUnprotected(error.description)
            }
        }
    }

    /// A failed git invocation, for logs.
    struct GitCommandError: Error, CustomStringConvertible {
        let description: String
    }

    /// Run `git` with stdin closed. Synchronous.
    static func runGit(_ args: [String]) -> Result<String, GitCommandError> {
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.environment = ShellEnvironment.shared.env
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return .failure(GitCommandError(description: "git \(args.joined(separator: " ")): \(error.localizedDescription)"))
        }
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let stderr = String(data: stderrData, encoding: .utf8) ?? ""
            return .failure(GitCommandError(
                description: "git \(args.joined(separator: " ")) exited \(process.terminationStatus): \(stderr.prefix(300))"))
        }
        return .success(String(data: stdoutData, encoding: .utf8) ?? "")
    }
}
