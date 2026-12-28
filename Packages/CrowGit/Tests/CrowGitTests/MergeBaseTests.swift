import Foundation
import Testing
@testable import CrowGit

/// CROW-1544: `GitManager.mergeBaseIntoBranch`, the `merge` strategy's update.
/// Real `git` against throwaway repos (a bare `origin` plus a clone), like
/// `RebaseTests`. Nothing leaves the temp directory.
@Suite("GitManager.mergeBaseIntoBranch (CROW-1544)")
struct MergeBaseTests {

    // MARK: - Push argv: never forced

    @Test func sameRepoPushHasNoForce() {
        let args = GitManager.mergePushArgs(worktreePath: "/w", branch: "feature/x", head: .origin)
        #expect(args == ["git", "-C", "/w", "push", "origin", "HEAD:refs/heads/feature/x"])
        #expect(!args.contains { $0.contains("--force") || $0.hasPrefix("+") })
    }

    @Test func forkPushHasNoForceAndGoesToTheFork() {
        let url = "git@github.com:contributor/project.git"
        let args = GitManager.mergePushArgs(
            worktreePath: "/w", branch: "feature/x",
            head: .fork(url: url, nameWithOwner: "contributor/project", expectedOid: "abc"))
        #expect(args == ["git", "-C", "/w", "push", url, "HEAD:refs/heads/feature/x"])
        #expect(!args.contains { $0.contains("--force") || $0.hasPrefix("+") })
        #expect(!args.contains("origin"))
    }

    // MARK: - Harness

    @discardableResult
    private func git(_ args: [String], in dir: String? = nil) -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        var full = ["git"]
        if let dir { full += ["-C", dir] }
        full += args
        p.arguments = full
        var env = ProcessInfo.processInfo.environment
        env["GIT_AUTHOR_NAME"] = "Test"; env["GIT_AUTHOR_EMAIL"] = "test@example.com"
        env["GIT_COMMITTER_NAME"] = "Test"; env["GIT_COMMITTER_EMAIL"] = "test@example.com"
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"; env["GIT_CONFIG_SYSTEM"] = "/dev/null"
        p.environment = env
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = outPipe
        try? p.run()
        p.waitUntilExit()
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    private func gitAvailable() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git", "--version"]
        p.standardOutput = Pipe(); p.standardError = Pipe()
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private func write(_ path: String, _ contents: String) {
        try? contents.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func sha(_ ref: String, in dir: String) -> String {
        git(["rev-parse", ref], in: dir).out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `origin` (bare) and a `work` clone with `main` and `feature`, both
    /// pushed. The clone gets a local identity so `GitManager`'s own `git
    /// merge` (which runs with the user's environment, not this harness's) can
    /// commit on any machine.
    private func makeRepo() -> (root: String, remote: String, work: String)? {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("merge-test-\(UUID().uuidString)")
        let remote = (root as NSString).appendingPathComponent("origin.git")
        let work = (root as NSString).appendingPathComponent("work")
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)

        guard git(["init", "--bare", "-b", "main", remote]).code == 0 else { return nil }
        guard git(["clone", remote, work]).code == 0 else { return nil }
        git(["config", "user.name", "Test"], in: work)
        git(["config", "user.email", "test@example.com"], in: work)
        git(["config", "commit.gpgsign", "false"], in: work)

        write((work as NSString).appendingPathComponent("shared.txt"), "base\n")
        git(["add", "."], in: work)
        git(["commit", "-m", "base"], in: work)
        guard git(["push", "-u", "origin", "main"], in: work).code == 0 else { return nil }

        git(["switch", "-c", "feature"], in: work)
        write((work as NSString).appendingPathComponent("feature.txt"), "feature\n")
        git(["add", "."], in: work)
        git(["commit", "-m", "feature change"], in: work)
        guard git(["push", "-u", "origin", "feature"], in: work).code == 0 else { return nil }
        return (root, remote, work)
    }

    /// Commit `contents` to `file` on `main` and push it, then go back to
    /// `feature`.
    private func advanceMain(_ work: String, file: String, contents: String) {
        git(["switch", "main"], in: work)
        write((work as NSString).appendingPathComponent(file), contents)
        git(["add", "."], in: work)
        git(["commit", "-m", "main moves on"], in: work)
        git(["push", "origin", "main"], in: work)
        git(["switch", "feature"], in: work)
    }

    private func isClean(_ work: String) -> Bool {
        git(["status", "--porcelain"], in: work).out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Integration

    /// The history the PR was reviewed at is kept: the old head is the new
    /// head's first parent, so nothing was rewritten, and the push was a
    /// plain fast-forward.
    @Test func cleanMergeIsPushedWithoutRewritingHistory() async throws {
        try #require(gitAvailable())
        guard let (root, remote, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }
        let reviewedHead = sha("feature", in: work)
        advanceMain(work, file: "other.txt", contents: "other\n")

        let outcome = await GitManager().mergeBaseIntoBranch(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .mergedAndPushed)

        let remoteHead = sha("feature", in: remote)
        #expect(remoteHead != reviewedHead)
        #expect(sha("\(remoteHead)^1", in: remote) == reviewedHead)
        #expect(sha("\(remoteHead)^2", in: remote) == sha("main", in: remote))
        #expect(isClean(work))
    }

    /// Conflicts abort cleanly: no merge in progress, the tree is clean, the
    /// branch hasn't moved, and nothing was pushed.
    @Test func conflictingMergeAbortsAndLeavesTheWorktreeClean() async throws {
        try #require(gitAvailable())
        guard let (root, remote, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }

        // Both sides change the same line of shared.txt.
        write((work as NSString).appendingPathComponent("shared.txt"), "feature side\n")
        git(["commit", "-am", "feature edits shared"], in: work)
        git(["push", "origin", "feature"], in: work)
        let featureHead = sha("feature", in: work)
        advanceMain(work, file: "shared.txt", contents: "main side\n")

        let outcome = await GitManager().mergeBaseIntoBranch(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .conflicts)

        #expect(isClean(work))
        #expect(git(["rev-parse", "-q", "--verify", "MERGE_HEAD"], in: work).code != 0)
        #expect(sha("HEAD", in: work) == featureHead)
        #expect(sha("feature", in: remote) == featureHead)
    }

    @Test func branchAlreadyContainingTheBaseIsANoOp() async throws {
        try #require(gitAvailable())
        guard let (root, remote, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }
        let head = sha("feature", in: work)

        let outcome = await GitManager().mergeBaseIntoBranch(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .alreadyUpToDate)
        #expect(sha("feature", in: remote) == head)
    }

    @Test func dirtyWorktreeIsLeftAlone() async throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }
        advanceMain(work, file: "other.txt", contents: "other\n")
        write((work as NSString).appendingPathComponent("feature.txt"), "uncommitted\n")

        let outcome = await GitManager().mergeBaseIntoBranch(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .dirtyWorktree)
    }

    /// The remote PR branch moved after the merge's fetch: the plain push is
    /// rejected (nothing is overwritten) and the local branch goes back to the
    /// head it merged into, so the next attempt doesn't read it as ahead.
    @Test func rejectedPushDropsTheUnpublishedMerge() async throws {
        try #require(gitAvailable())
        guard let (root, remote, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }
        advanceMain(work, file: "other.txt", contents: "other\n")
        let localHead = sha("feature", in: work)

        // A pre-receive hook on origin refuses every push to feature.
        let hook = (remote as NSString).appendingPathComponent("hooks/pre-receive")
        write(hook, "#!/bin/sh\necho 'feature is protected' >&2\nexit 1\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)

        let outcome = await GitManager().mergeBaseIntoBranch(
            worktreePath: work, branch: "feature", baseBranch: "main")
        guard case .failed(let msg) = outcome else {
            Issue.record("expected .failed, got \(outcome)"); return
        }
        #expect(msg.contains("push rejected"))
        #expect(sha("HEAD", in: work) == localHead)
        #expect(isClean(work))
    }

    // MARK: - rebaseOntoBase on a branch the base was merged into (#1967)

    /// Main and `feature` change the same line, and an agent merges main in,
    /// resolves it and pushes. `git rebase` would drop that merge.
    private func resolveConflictByMerging(_ work: String) {
        write((work as NSString).appendingPathComponent("shared.txt"), "feature line\n")
        git(["commit", "-am", "feature changes the shared line"], in: work)
        advanceMain(work, file: "shared.txt", contents: "main line\n")
        #expect(git(["merge", "origin/main"], in: work).code != 0)
        write((work as NSString).appendingPathComponent("shared.txt"), "both lines\n")
        git(["commit", "-am", "Merge main, keeping both"], in: work)
        git(["push", "origin", "feature"], in: work)
    }

    @Test func aResolvedConflictStaysResolvedWhenTheBaseMovesOn() async throws {
        try #require(gitAvailable())
        guard let (root, remote, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }
        resolveConflictByMerging(work)
        let resolved = sha("feature", in: work)
        advanceMain(work, file: "other.txt", contents: "other\n")
        #expect(git(["rebase", "origin/main"], in: work).code != 0, "a plain rebase conflicts again")
        git(["rebase", "--abort"], in: work)

        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .mergedAndPushed)
        #expect(sha("feature^1", in: remote) == resolved)
        #expect(git(["show", "feature:shared.txt"], in: remote).out == "both lines\n")
        #expect(git(["show", "feature:other.txt"], in: remote).out == "other\n")
        #expect(isClean(work))
    }

    @Test func aNewConflictAfterAMergeIsHandedOffWithTheMergeIntact() async throws {
        try #require(gitAvailable())
        guard let (root, remote, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }
        resolveConflictByMerging(work)
        let resolved = sha("feature", in: work)
        advanceMain(work, file: "shared.txt", contents: "main changes it again\n")

        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .conflicts)
        #expect(sha("HEAD", in: work) == resolved)
        #expect(sha("feature", in: remote) == resolved)
        #expect(isClean(work))
    }

    /// A merge of some other branch isn't an update from the base.
    @Test func aMergeOfAnotherBranchStillRebases() async throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }
        git(["switch", "-c", "side"], in: work)
        write((work as NSString).appendingPathComponent("side.txt"), "side\n")
        git(["add", "."], in: work)
        git(["commit", "-m", "side work"], in: work)
        git(["switch", "feature"], in: work)
        git(["merge", "--no-ff", "--no-edit", "side"], in: work)
        git(["push", "origin", "feature"], in: work)
        advanceMain(work, file: "other.txt", contents: "other\n")

        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .rebasedAndPushed)
    }
}
