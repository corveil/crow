import Foundation
import Testing
@testable import CrowGit

/// CROW-1785: a repo that tracks `.claude/settings.local.json`. Crow's per-session
/// edits to it must not block auto-rebase, must not be committable by
/// `git add -A`, and must survive a rebase or merge that changes the committed
/// version. Real `git` against throwaway repos, like `RebaseTests`.
@Suite("TrackedLocalSettings (CROW-1785)")
struct TrackedLocalSettingsTests {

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
        // `$XDG_CONFIG_HOME/git/ignore` is read even with GIT_CONFIG_GLOBAL
        // nulled, and a developer's often ignores this very file.
        env["XDG_CONFIG_HOME"] = "/nonexistent-crow-test-xdg"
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
        git(["--version"]).code == 0
    }

    private func write(_ path: String, _ contents: String) {
        try? FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? contents.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func read(_ path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8)
    }

    private let committed = "{\"permissions\":{}}\n"
    private let crowWritten = "{\"env\":{\"CROW_SESSION_ID\":\"live\",\"ANTHROPIC_CUSTOM_HEADERS\":\"x-corveil-key: sk-citadel-TESTTESTTEST\"}}\n"

    private func settingsPath(_ work: String) -> String {
        (work as NSString).appendingPathComponent(TrackedLocalSettings.relativePath)
    }

    /// `origin` (bare) + a `work` clone with `main` and `feature`, both pushed.
    /// `main`'s first commit tracks `.claude/settings.local.json` when `tracked`.
    private func makeRepo(tracked: Bool = true) -> (root: String, remote: String, work: String)? {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("tracked-settings-test-\(UUID().uuidString)")
        let remote = (root as NSString).appendingPathComponent("origin.git")
        let work = (root as NSString).appendingPathComponent("work")
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)

        guard git(["init", "--bare", "-b", "main", remote]).code == 0 else { return nil }
        guard git(["clone", remote, work]).code == 0 else { return nil }

        write((work as NSString).appendingPathComponent("base.txt"), "base\n")
        if tracked { write(settingsPath(work), committed) }
        git(["add", "."], in: work)
        git(["commit", "-m", "base"], in: work)
        guard git(["push", "-u", "origin", "main"], in: work).code == 0 else { return nil }

        git(["switch", "-c", "feature"], in: work)
        write((work as NSString).appendingPathComponent("feature.txt"), "feature\n")
        git(["add", "feature.txt"], in: work)
        git(["commit", "-m", "feature change"], in: work)
        guard git(["push", "-u", "origin", "feature"], in: work).code == 0 else { return nil }
        return (root, remote, work)
    }

    /// Commit `files` on `main`, push, and switch back to `feature`.
    private func advanceMain(_ work: String, _ files: [String: String]) {
        git(["switch", "main"], in: work)
        for (name, contents) in files {
            write((work as NSString).appendingPathComponent(name), contents)
            git(["add", name], in: work)
        }
        git(["commit", "-m", "main moves on"], in: work)
        git(["push", "origin", "main"], in: work)
        git(["switch", "feature"], in: work)
    }

    private func isSkipWorktree(_ work: String) -> Bool {
        git(["ls-files", "-v", "--", TrackedLocalSettings.relativePath], in: work).out.hasPrefix("S ")
    }

    private func porcelain(_ work: String) -> String {
        git(["status", "--porcelain"], in: work).out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func cleanup(_ root: String) {
        try? FileManager.default.removeItem(atPath: root)
    }

    // MARK: - protect

    @Test func protectIsANoOpWhenTheRepoDoesNotTrackTheFile() throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo(tracked: false) else { Issue.record("setup failed"); return }
        defer { cleanup(root) }
        #expect(TrackedLocalSettings.protect(worktreePath: work) == .notTracked)
        #expect(!TrackedLocalSettings.protect(worktreePath: work).isTracked)
    }

    @Test func protectHidesCrowsEditsFromStatusAndCommits() throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { cleanup(root) }

        #expect(TrackedLocalSettings.protect(worktreePath: work) == .protected(newlySet: true))
        #expect(TrackedLocalSettings.protect(worktreePath: work) == .protected(newlySet: false))
        #expect(isSkipWorktree(work))

        write(settingsPath(work), crowWritten)
        #expect(porcelain(work).isEmpty)

        // An agent's `git add -A && git commit` can't pick it up …
        write((work as NSString).appendingPathComponent("agent.txt"), "work\n")
        git(["add", "-A"], in: work)
        git(["commit", "-m", "agent work"], in: work)
        let committedFiles = git(["show", "--name-only", "--format=", "HEAD"], in: work).out
        #expect(committedFiles.contains("agent.txt"))
        #expect(!committedFiles.contains("settings.local.json"))
        // … nor can an explicit `git add -f`.
        #expect(git(["add", "-f", TrackedLocalSettings.relativePath], in: work).code != 0)
        #expect(git(["diff", "--cached", "--name-only"], in: work).out.isEmpty)
        #expect(read(settingsPath(work)) == crowWritten)
    }

    @Test func protectReportsAFailureOutsideARepo() throws {
        try #require(gitAvailable())
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("not-a-repo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { cleanup(dir) }
        guard case .failed = TrackedLocalSettings.protect(worktreePath: dir) else {
            Issue.record("expected .failed outside a repo"); return
        }
    }

    // MARK: - Dirty gate

    @Test func cleanForUpdateIgnoresOnlyCrowsUnstagedSettingsEdit() {
        #expect(GitManager.isCleanForUpdate(porcelain: ""))
        #expect(GitManager.isCleanForUpdate(porcelain: "\n"))
        #expect(GitManager.isCleanForUpdate(porcelain: " M .claude/settings.local.json\n"))
        // Staged: someone meant to commit it.
        #expect(!GitManager.isCleanForUpdate(porcelain: "M  .claude/settings.local.json\n"))
        #expect(!GitManager.isCleanForUpdate(porcelain: "MM .claude/settings.local.json\n"))
        #expect(!GitManager.isCleanForUpdate(porcelain: " D .claude/settings.local.json\n"))
        #expect(!GitManager.isCleanForUpdate(porcelain: " M .claude/settings.json\n"))
        #expect(!GitManager.isCleanForUpdate(porcelain: " M .claude/settings.local.json\n M feature.txt\n"))
        #expect(!GitManager.isCleanForUpdate(porcelain: "?? scratch.txt\n"))
    }

    // MARK: - Rebase

    /// A worktree from before the bit was set: Crow's edit shows as ` M`. It no
    /// longer blocks the rebase, and it's still there afterwards.
    @Test func rebaseGoesAheadOverAnUnprotectedCrowEdit() async throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { cleanup(root) }

        advanceMain(work, ["other.txt": "other\n"])
        write(settingsPath(work), crowWritten)

        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .rebasedAndPushed)
        #expect(FileManager.default.fileExists(atPath: (work as NSString).appendingPathComponent("other.txt")))
        #expect(read(settingsPath(work)) == crowWritten)
        #expect(porcelain(work) == "M .claude/settings.local.json")
        #expect(!isSkipWorktree(work))
    }

    /// The base changes the committed file: without parking, git stops with
    /// "would be overwritten". Crow's bytes and the bit come back afterwards.
    @Test func rebaseParksAndRestoresWhenTheBaseChangesTheFile() async throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { cleanup(root) }

        let upstream = "{\"permissions\":{\"allow\":[\"Bash(ls)\"]}}\n"
        advanceMain(work, [TrackedLocalSettings.relativePath: upstream])
        #expect(TrackedLocalSettings.protect(worktreePath: work) == .protected(newlySet: true))
        write(settingsPath(work), crowWritten)

        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .rebasedAndPushed)
        #expect(read(settingsPath(work)) == crowWritten)
        #expect(isSkipWorktree(work))
        #expect(porcelain(work).isEmpty)
        // The rebased branch carries the base's committed version, not Crow's.
        #expect(git(["show", "HEAD:\(TrackedLocalSettings.relativePath)"], in: work).out == upstream)
    }

    /// Review Red: parking runs `git checkout --`, which recreates the file at
    /// git's 0644. Crow's restored bytes (which can hold the gateway key) must
    /// come back owner-only.
    @Test func restoreKeepsTheFileOwnerOnly() async throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { cleanup(root) }

        advanceMain(work, [TrackedLocalSettings.relativePath: "{\"upstream\":1}\n"])
        #expect(TrackedLocalSettings.protect(worktreePath: work) == .protected(newlySet: true))
        write(settingsPath(work), crowWritten)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settingsPath(work))

        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .rebasedAndPushed)
        #expect(read(settingsPath(work)) == crowWritten)
        let mode = try FileManager.default.attributesOfItem(atPath: settingsPath(work))[.posixPermissions] as? NSNumber
        #expect(mode?.uint16Value == 0o600)
    }

    /// A Crow file that was 0644 (no gateway env yet) comes back 0600 too:
    /// narrowing never hurts, and the bytes are Crow's.
    @Test func restoreNarrowsAWorldReadableFile() async throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { cleanup(root) }

        advanceMain(work, [TrackedLocalSettings.relativePath: "{\"upstream\":2}\n"])
        write(settingsPath(work), crowWritten)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: settingsPath(work))

        let outcome = await GitManager().mergeBaseIntoBranch(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .mergedAndPushed)
        #expect(read(settingsPath(work)) == crowWritten)
        let mode = try FileManager.default.attributesOfItem(atPath: settingsPath(work))[.posixPermissions] as? NSNumber
        #expect(mode?.uint16Value == 0o600)
    }

    @Test func restoredModeIsOwnerOnly() {
        #expect(GitManager.restoredSettingsMode(original: nil) == 0o600)
        #expect(GitManager.restoredSettingsMode(original: 0o600) == 0o600)
        #expect(GitManager.restoredSettingsMode(original: 0o644) == 0o600)
        #expect(GitManager.restoredSettingsMode(original: 0o755) == 0o700)
        #expect(GitManager.restoredSettingsMode(original: 0o400) == 0o600)
    }

    /// The base doesn't touch the file and the bit is set: nothing is parked,
    /// so the agent's live file is never swapped out.
    @Test func rebaseLeavesAProtectedFileAloneWhenTheBaseDoesNotChangeIt() async throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { cleanup(root) }

        advanceMain(work, ["other.txt": "other\n"])
        #expect(TrackedLocalSettings.protect(worktreePath: work) == .protected(newlySet: true))
        write(settingsPath(work), crowWritten)
        let inodeBefore = try FileManager.default.attributesOfItem(atPath: settingsPath(work))[.systemFileNumber] as? Int

        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .rebasedAndPushed)
        #expect(read(settingsPath(work)) == crowWritten)
        #expect(isSkipWorktree(work))
        let inodeAfter = try FileManager.default.attributesOfItem(atPath: settingsPath(work))[.systemFileNumber] as? Int
        #expect(inodeBefore == inodeAfter)
    }

    /// Review Yellow (r2): the tips agree on the file, but the feature history
    /// writes it and then puts it back. `git rebase` replays each of those
    /// commits, and a pick that writes a `skip-worktree` path with local
    /// changes stops with "would be overwritten", so it has to be parked.
    @Test func rebaseParksWhenAPickedCommitWritesTheFileEvenIfTheTipsAgree() async throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { cleanup(root) }

        write(settingsPath(work), "{\"temporary\":true}\n")
        git(["commit", "-am", "feature touches settings"], in: work)
        write(settingsPath(work), committed)
        git(["commit", "-am", "feature puts settings back"], in: work)
        git(["push", "origin", "feature"], in: work)
        advanceMain(work, ["other.txt": "other\n"])
        // The tips agree; only the replay writes the file.
        #expect(git(["rev-parse", "HEAD:\(TrackedLocalSettings.relativePath)"], in: work).out
            == git(["rev-parse", "origin/main:\(TrackedLocalSettings.relativePath)"], in: work).out)

        #expect(TrackedLocalSettings.protect(worktreePath: work) == .protected(newlySet: true))
        write(settingsPath(work), crowWritten)

        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .rebasedAndPushed)
        #expect(read(settingsPath(work)) == crowWritten)
        #expect(isSkipWorktree(work))
        #expect(porcelain(work).isEmpty)
        #expect(FileManager.default.fileExists(atPath: (work as NSString).appendingPathComponent("other.txt")))
    }

    @Test func conflictStillRestoresTheParkedFile() async throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { cleanup(root) }

        write((work as NSString).appendingPathComponent("base.txt"), "feature-edit\n")
        git(["commit", "-am", "feature edits base"], in: work)
        git(["push", "origin", "feature"], in: work)
        advanceMain(work, [
            "base.txt": "main-edit\n",
            TrackedLocalSettings.relativePath: "{\"upstream\":true}\n",
        ])
        #expect(TrackedLocalSettings.protect(worktreePath: work) == .protected(newlySet: true))
        write(settingsPath(work), crowWritten)

        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .conflicts)
        #expect(read(settingsPath(work)) == crowWritten)
        #expect(isSkipWorktree(work))
        #expect(porcelain(work).isEmpty)
    }

    /// A staged settings change is someone's intent to commit it: still dirty.
    @Test func stagedSettingsChangeIsStillDirty() async throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { cleanup(root) }

        advanceMain(work, ["other.txt": "other\n"])
        write(settingsPath(work), crowWritten)
        git(["add", TrackedLocalSettings.relativePath], in: work)

        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .dirtyWorktree)
        #expect(read(settingsPath(work)) == crowWritten)
    }

    /// The local branch is behind its remote, and the remote head changed the
    /// file: the fast-forward needs the file parked too.
    @Test func fastForwardParksWhenTheRemoteHeadChangesTheFile() async throws {
        try #require(gitAvailable())
        guard let (root, remote, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { cleanup(root) }

        // Someone else pushes a settings change to `feature`.
        let other = (root as NSString).appendingPathComponent("other")
        #expect(git(["clone", "-b", "feature", remote, other]).code == 0)
        write(settingsPath(other), "{\"pushed\":true}\n")
        git(["commit", "-am", "teammate edits settings"], in: other)
        #expect(git(["push", "origin", "feature"], in: other).code == 0)

        advanceMain(work, ["other.txt": "other\n"])
        #expect(TrackedLocalSettings.protect(worktreePath: work) == .protected(newlySet: true))
        write(settingsPath(work), crowWritten)

        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .rebasedAndPushed)
        #expect(read(settingsPath(work)) == crowWritten)
        #expect(isSkipWorktree(work))
        #expect(git(["show", "HEAD:\(TrackedLocalSettings.relativePath)"], in: work).out == "{\"pushed\":true}\n")
    }

    /// Already up to date: nothing is parked, nothing changes.
    @Test func upToDateBranchIsNotTouched() async throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { cleanup(root) }

        write(settingsPath(work), crowWritten)
        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .alreadyUpToDate)
        #expect(read(settingsPath(work)) == crowWritten)
    }

    // MARK: - Merge

    @Test func mergeParksAndRestoresWhenTheBaseChangesTheFile() async throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { cleanup(root) }

        let upstream = "{\"merged\":true}\n"
        advanceMain(work, [TrackedLocalSettings.relativePath: upstream])
        write(settingsPath(work), crowWritten)  // unprotected, legacy worktree

        let outcome = await GitManager().mergeBaseIntoBranch(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .mergedAndPushed)
        #expect(read(settingsPath(work)) == crowWritten)
        #expect(git(["show", "HEAD:\(TrackedLocalSettings.relativePath)"], in: work).out == upstream)
        #expect(porcelain(work) == "M .claude/settings.local.json")
    }

    @Test func mergeOverAProtectedFileTheBaseDoesNotChange() async throws {
        try #require(gitAvailable())
        guard let (root, _, work) = makeRepo() else { Issue.record("setup failed"); return }
        defer { cleanup(root) }

        advanceMain(work, ["other.txt": "other\n"])
        #expect(TrackedLocalSettings.protect(worktreePath: work) == .protected(newlySet: true))
        write(settingsPath(work), crowWritten)

        let outcome = await GitManager().mergeBaseIntoBranch(
            worktreePath: work, branch: "feature", baseBranch: "main")
        #expect(outcome == .mergedAndPushed)
        #expect(read(settingsPath(work)) == crowWritten)
        #expect(isSkipWorktree(work))
        #expect(porcelain(work).isEmpty)
    }
}
