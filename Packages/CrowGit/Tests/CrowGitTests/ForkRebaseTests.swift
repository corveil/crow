import Foundation
import Testing
@testable import CrowGit

/// #1590: `behindBase` / `rebaseOntoBase` for a PR whose head lives on a fork.
///
/// Two local bare repos stand in for GitHub: `origin.git` (the base repository,
/// which never has the PR branch) and `fork.git` (which holds it). The worktree
/// is a clone of `origin` whose `feature` branch was pushed to the fork **by
/// path, with no remote added** — exactly the shape of BerriAI/litellm#56607.
/// No network. Skipped automatically if `git` isn't on PATH.
@Suite("GitManager fork PR heads (#1590)")
struct ForkRebaseTests {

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
        git(["--version"]).code == 0
    }

    private func write(_ path: String, _ contents: String) {
        try? contents.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func sha(_ ref: String, in dir: String) -> String {
        git(["rev-parse", ref], in: dir).out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct Repos {
        let root: String
        let origin: String
        let fork: String
        let work: String
    }

    /// `origin.git` has `main`; `fork.git` has `feature` (one commit on top of
    /// `main`); the worktree has `feature` checked out and no fork remote.
    private func makeRepos() -> Repos? {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("fork-rebase-test-\(UUID().uuidString)")
        let origin = (root as NSString).appendingPathComponent("origin.git")
        let fork = (root as NSString).appendingPathComponent("fork.git")
        let work = (root as NSString).appendingPathComponent("work")
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)

        guard git(["init", "--bare", "-b", "main", origin]).code == 0,
              git(["init", "--bare", "-b", "main", fork]).code == 0,
              git(["clone", origin, work]).code == 0 else { return nil }

        write((work as NSString).appendingPathComponent("base.txt"), "base\n")
        git(["add", "."], in: work)
        git(["commit", "-m", "base"], in: work)
        guard git(["push", "-u", "origin", "main"], in: work).code == 0 else { return nil }

        git(["switch", "-c", "feature"], in: work)
        write((work as NSString).appendingPathComponent("feature.txt"), "feature\n")
        git(["add", "."], in: work)
        git(["commit", "-m", "feature change"], in: work)
        // Pushed by path: the worktree's only remote is still `origin`.
        guard git(["push", fork, "feature"], in: work).code == 0 else { return nil }
        return Repos(root: root, origin: origin, fork: fork, work: work)
    }

    /// Advance `origin/main` with a non-conflicting commit.
    private func advanceMain(_ r: Repos, file: String = "other.txt") {
        git(["switch", "main"], in: r.work)
        write((r.work as NSString).appendingPathComponent(file), "\(file)\n")
        git(["add", "."], in: r.work)
        git(["commit", "-m", "main: \(file)"], in: r.work)
        git(["push", "origin", "main"], in: r.work)
        git(["switch", "feature"], in: r.work)
    }

    private func forkHead(_ r: Repos, expectedOid: String? = nil) -> HeadRemote {
        .fork(url: r.fork, nameWithOwner: "contributor/project",
              expectedOid: expectedOid ?? sha("feature", in: r.fork))
    }

    // MARK: - The ticket's failure

    @Test func originOnlyProbeOfAForkBranchIsHeadUnavailableNotUnknown() async throws {
        try #require(gitAvailable())
        guard let r = makeRepos() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: r.root) }

        // Today's call shape: the branch isn't on origin. That used to be
        // `.unknown` → "attempting anyway" → three failures → stuck.
        let state = await GitManager().behindBase(worktreePath: r.work, branch: "feature", baseBranch: "main")
        guard case .headUnavailable(let msg) = state else {
            Issue.record("expected .headUnavailable, got \(state)"); return
        }
        #expect(msg.contains("feature"))
    }

    @Test func originOnlyRebaseOfAForkBranchIsSkippedNotFailed() async throws {
        try #require(gitAvailable())
        guard let r = makeRepos() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: r.root) }

        let outcome = await GitManager().rebaseOntoBase(worktreePath: r.work, branch: "feature", baseBranch: "main")
        guard case .skipped(.headRefMissing, _) = outcome else {
            Issue.record("expected .skipped(.headRefMissing), got \(outcome)"); return
        }
    }

    // MARK: - behindBase from the fork

    @Test func behindCheckFetchesTheHeadFromTheFork() async throws {
        try #require(gitAvailable())
        guard let r = makeRepos() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: r.root) }

        let upToDate = await GitManager().behindBase(
            worktreePath: r.work, branch: "feature", baseBranch: "main", head: forkHead(r))
        #expect(upToDate == .upToDate)

        advanceMain(r)
        let behind = await GitManager().behindBase(
            worktreePath: r.work, branch: "feature", baseBranch: "main", head: forkHead(r))
        #expect(behind == .behind(1))

        // Fetched into a Crow-owned ref; no remote was added to the worktree.
        #expect(sha(GitManager.forkHeadRef(branch: "feature"), in: r.work) == sha("feature", in: r.fork))
        #expect(git(["remote"], in: r.work).out.trimmingCharacters(in: .whitespacesAndNewlines) == "origin")
    }

    @Test func behindCheckReportsAMissingForkBranchAsHeadUnavailable() async throws {
        try #require(gitAvailable())
        guard let r = makeRepos() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: r.root) }

        git(["push", r.fork, "--delete", "feature"], in: r.work)
        let state = await GitManager().behindBase(
            worktreePath: r.work, branch: "feature", baseBranch: "main", head: forkHead(r, expectedOid: ""))
        guard case .headUnavailable = state else {
            Issue.record("expected .headUnavailable, got \(state)"); return
        }
    }

    @Test func anUnreachableForkIsUnknownNotHeadUnavailable() async throws {
        try #require(gitAvailable())
        guard let r = makeRepos() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: r.root) }

        // Can't reach the remote at all (the network/auth shape): that keeps
        // today's retry behaviour, so it must not read as a missing ref.
        let gone = HeadRemote.fork(url: (r.root as NSString).appendingPathComponent("nope.git"),
                                   nameWithOwner: "x/y", expectedOid: "")
        let state = await GitManager().behindBase(
            worktreePath: r.work, branch: "feature", baseBranch: "main", head: gone)
        guard case .unknown = state else {
            Issue.record("expected .unknown, got \(state)"); return
        }
    }

    // MARK: - rebaseOntoBase to the fork

    @Test func conflictingOrBehindForkPRIsRebasedAndPushedToTheForkNotOrigin() async throws {
        try #require(gitAvailable())
        guard let r = makeRepos() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: r.root) }

        advanceMain(r)
        let before = sha("feature", in: r.fork)
        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: r.work, branch: "feature", baseBranch: "main", head: forkHead(r))
        #expect(outcome == .rebasedAndPushed)

        // The fork's branch moved to the rebased head, which contains main.
        let after = sha("feature", in: r.fork)
        #expect(after != before)
        #expect(after == sha("HEAD", in: r.work))
        #expect(git(["merge-base", "--is-ancestor", sha("main", in: r.origin), after], in: r.fork).code == 0)
        // Origin never got the branch.
        #expect(git(["rev-parse", "--verify", "refs/heads/feature"], in: r.origin).code != 0)
    }

    @Test func aStaleLocalBranchIsFastForwardedToTheForkHeadFirst() async throws {
        try #require(gitAvailable())
        guard let r = makeRepos() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: r.root) }

        // Someone pushed to the fork from elsewhere; the worktree is behind it.
        let other = (r.root as NSString).appendingPathComponent("other")
        git(["clone", "-b", "feature", r.fork, other])
        write((other as NSString).appendingPathComponent("more.txt"), "more\n")
        git(["add", "."], in: other)
        git(["commit", "-m", "more"], in: other)
        #expect(git(["push", "origin", "feature"], in: other).code == 0)

        advanceMain(r)
        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: r.work, branch: "feature", baseBranch: "main", head: forkHead(r))
        #expect(outcome == .rebasedAndPushed)
        #expect(FileManager.default.fileExists(atPath: (r.work as NSString).appendingPathComponent("more.txt")))
    }

    @Test func aPRHeadThatDisagreesWithTheForkIsNotRewritten() async throws {
        try #require(gitAvailable())
        guard let r = makeRepos() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: r.root) }

        advanceMain(r)
        let before = sha("feature", in: r.fork)
        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: r.work, branch: "feature", baseBranch: "main",
            head: forkHead(r, expectedOid: String(repeating: "a", count: 40)))
        guard case .failed(let msg) = outcome else {
            Issue.record("expected .failed, got \(outcome)"); return
        }
        #expect(msg.contains("not rewriting"))
        #expect(sha("feature", in: r.fork) == before)
    }

    @Test func aForkWithoutTheBranchIsSkipped() async throws {
        try #require(gitAvailable())
        guard let r = makeRepos() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: r.root) }

        git(["push", r.fork, "--delete", "feature"], in: r.work)
        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: r.work, branch: "feature", baseBranch: "main", head: forkHead(r, expectedOid: ""))
        guard case .skipped(.headRefMissing, let detail) = outcome else {
            Issue.record("expected .skipped(.headRefMissing), got \(outcome)"); return
        }
        #expect(detail.contains("contributor/project"))
    }

    @Test func aPushTheForkRefusesForPermissionsIsSkippedAndUndone() async throws {
        try #require(gitAvailable())
        guard let r = makeRepos() else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: r.root) }

        // A pre-receive hook that answers the way GitHub does for someone
        // else's fork. `core.hooksPath` is set on the repo so a global hooks
        // path can't shadow it.
        let hooks = (r.fork as NSString).appendingPathComponent("hooks")
        let hook = (hooks as NSString).appendingPathComponent("pre-receive")
        write(hook, "#!/bin/sh\necho 'Permission to contributor/project.git denied to crow-bot.' >&2\nexit 1\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        git(["config", "core.hooksPath", hooks], in: r.fork)

        advanceMain(r)
        let before = sha("feature", in: r.fork)
        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: r.work, branch: "feature", baseBranch: "main", head: forkHead(r))
        guard case .skipped(.pushNotPermitted, _) = outcome else {
            Issue.record("expected .skipped(.pushNotPermitted), got \(outcome)"); return
        }
        #expect(sha("feature", in: r.fork) == before)
        // The unpublishable rewrite was rolled back to the head we started from.
        #expect(sha("HEAD", in: r.work) == before)
        #expect(git(["status", "--porcelain"], in: r.work).out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// Review of #1591: the SSH rewrite reached the fetch but not the push, so
    /// an SSH-only worktree fetched the fork over SSH and then pushed to its
    /// HTTPS web URL, where it has no credentials. `insteadOf` maps both
    /// GitHub URL shapes onto local paths — SSH to the real bare repos, HTTPS
    /// to nothing — so the push succeeds only over the rewritten SSH URL, and
    /// nothing touches the network.
    @Test func anSSHOriginFetchesAndPushesTheForkOverSSH() async throws {
        try #require(gitAvailable())
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("fork-ssh-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let sshRoot = (root as NSString).appendingPathComponent("ssh")
        let origin = (sshRoot as NSString).appendingPathComponent("upstream/project.git")
        let fork = (sshRoot as NSString).appendingPathComponent("contributor/project.git")
        let work = (root as NSString).appendingPathComponent("work")
        try FileManager.default.createDirectory(atPath: sshRoot, withIntermediateDirectories: true)
        #expect(git(["init", "--bare", "-b", "main", origin]).code == 0)
        #expect(git(["init", "--bare", "-b", "main", fork]).code == 0)
        #expect(git(["clone", origin, work]).code == 0)

        git(["config", "url.\(sshRoot)/.insteadOf", "git@github.com:"], in: work)
        git(["config", "url.\(root)/no-https-credentials/.insteadOf", "https://github.com/"], in: work)
        git(["remote", "set-url", "origin", "git@github.com:upstream/project.git"], in: work)

        write((work as NSString).appendingPathComponent("base.txt"), "base\n")
        git(["add", "."], in: work)
        git(["commit", "-m", "base"], in: work)
        #expect(git(["push", "-u", "origin", "main"], in: work).code == 0)
        git(["switch", "-c", "feature"], in: work)
        write((work as NSString).appendingPathComponent("feature.txt"), "feature\n")
        git(["add", "."], in: work)
        git(["commit", "-m", "feature change"], in: work)
        #expect(git(["push", "git@github.com:contributor/project.git", "feature"], in: work).code == 0)

        git(["switch", "main"], in: work)
        write((work as NSString).appendingPathComponent("other.txt"), "other\n")
        git(["add", "."], in: work)
        git(["commit", "-m", "main moves on"], in: work)
        #expect(git(["push", "origin", "main"], in: work).code == 0)
        git(["switch", "feature"], in: work)

        // What GitHub reports: the fork's HTTPS web URL.
        let head = HeadRemote.fork(
            url: "https://github.com/contributor/project", nameWithOwner: "contributor/project",
            expectedOid: sha("feature", in: fork))
        let outcome = await GitManager().rebaseOntoBase(
            worktreePath: work, branch: "feature", baseBranch: "main", head: head)
        #expect(outcome == .rebasedAndPushed)
        #expect(sha("feature", in: fork) == sha("HEAD", in: work))
    }

    // MARK: - Push argv (the lease)

    @Test func forkPushTargetsTheForkURLWithAnExplicitLease() {
        let oid = String(repeating: "b", count: 40)
        let args = GitManager.pushArgs(
            worktreePath: "/w", branch: "feature/x",
            head: .fork(url: "git@github.com:contributor/project.git", nameWithOwner: "contributor/project",
                        expectedOid: oid),
            leaseOid: oid)
        #expect(args == [
            "git", "-C", "/w", "push",
            "--force-with-lease=refs/heads/feature/x:\(oid)",
            "git@github.com:contributor/project.git", "HEAD:refs/heads/feature/x",
        ])
        #expect(!args.contains("origin"))
    }

    @Test func sameRepoPushIsUnchanged() {
        #expect(GitManager.pushArgs(worktreePath: "/w", branch: "feature/x", head: .origin, leaseOid: "x")
            == ["git", "-C", "/w", "push", "--force-with-lease", "origin", "feature/x"])
    }

    // MARK: - Classifiers

    @Test func permissionDenialsAreRecognised() {
        #expect(GitManager.isPushPermissionDenied(stderr:
            "remote: Permission to contributor/project.git denied to crow-bot.\n"
            + "fatal: unable to access 'https://github.com/contributor/project/': "
            + "The requested URL returned error: 403"))
        #expect(GitManager.isPushPermissionDenied(stderr:
            "ERROR: Permission to contributor/project.git denied to crow-bot.\n"
            + "fatal: Could not read from remote repository."))
        #expect(GitManager.isPushPermissionDenied(stderr:
            "remote: You are not allowed to push code to this project."))
    }

    @Test func leaseRejectionsAndAuthFailuresAreNotPermissionDenials() {
        #expect(!GitManager.isPushPermissionDenied(stderr:
            " ! [rejected]        feature -> feature (stale info)\nerror: failed to push some refs"))
        #expect(!GitManager.isPushPermissionDenied(stderr:
            "git@github.com: Permission denied (publickey).\nfatal: Could not read from remote repository."))
        #expect(!GitManager.isPushPermissionDenied(stderr:
            "fatal: unable to access 'https://github.com/x/y/': Could not resolve host: github.com"))
        // Review of #1591: a bare 403 is not "not yours". GitHub answers 403
        // when SAML SSO needs re-authorizing, which the operator can fix, so it
        // must keep retrying rather than latch as a silent skip.
        #expect(!GitManager.isPushPermissionDenied(stderr:
            "remote: The 'acme' organization has enabled or enforced SAML SSO. To access\n"
            + "remote: this repository, you must re-authorize the OAuth Application.\n"
            + "fatal: unable to access 'https://github.com/acme/y/': The requested URL returned error: 403"))
        #expect(!GitManager.isPushPermissionDenied(stderr:
            "fatal: unable to access 'https://github.com/x/y/': The requested URL returned error: 403"))
    }

    @Test func forkURLFollowsOriginsTransport() {
        let web = "https://github.com/contributor/project"
        let nwo = "contributor/project"
        #expect(GitManager.forkURL(originURL: "git@github.com:upstream/project.git\n",
                                   headRepoURL: web, headRepoNameWithOwner: nwo)
            == "git@github.com:contributor/project.git")
        #expect(GitManager.forkURL(originURL: "git@github.com:upstream/project",
                                   headRepoURL: web, headRepoNameWithOwner: nwo)
            == "git@github.com:contributor/project")
        #expect(GitManager.forkURL(originURL: "ssh://git@github.com/upstream/project.git",
                                   headRepoURL: web, headRepoNameWithOwner: nwo)
            == "ssh://git@github.com/contributor/project.git")
        // HTTPS is never rewritten, so a token in origin's URL can't be copied.
        #expect(GitManager.forkURL(originURL: "https://x-access-token:sekret@github.com/upstream/project.git",
                                   headRepoURL: web, headRepoNameWithOwner: nwo) == web)
        // Another host, a local path, or no owner/name: the web URL as given.
        #expect(GitManager.forkURL(originURL: "git@gitlab.com:upstream/project.git",
                                   headRepoURL: web, headRepoNameWithOwner: nwo) == web)
        #expect(GitManager.forkURL(originURL: "/tmp/origin.git",
                                   headRepoURL: "/tmp/fork.git", headRepoNameWithOwner: nwo) == "/tmp/fork.git")
        #expect(GitManager.forkURL(originURL: "git@github.com:upstream/project.git",
                                   headRepoURL: web, headRepoNameWithOwner: "") == web)
    }
}
