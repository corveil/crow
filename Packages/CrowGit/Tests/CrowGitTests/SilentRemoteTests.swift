import Foundation
import Testing
#if canImport(Glibc)
import Glibc
#endif
@testable import CrowGit

/// What `GitManager` does when a remote takes the connection and then says
/// nothing: the command is stopped, the worktree is left whole, the next attempt
/// works, and other clones don't wait.
///
/// The remote is real git in a temp folder, behind a fake `ssh` that logs each
/// call and does what the file `mode` says.
@Suite("GitManager and a silent remote", .serialized)
struct SilentRemoteTests {

    /// A bare `origin`, and a clone on `feature` whose `main` moved on.
    final class Repo: Sendable {
        let root: String
        let work: String
        var origin: String { root + "/origin.git" }
        private var ssh: String { root + "/ssh" }

        init() throws {
            root = NSTemporaryDirectory() + "silent-remote-\(UUID().uuidString)"
            work = root + "/work"
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            // The last argument is the remote command; `host:/path` makes git
            // ask for `/path`, which is here.
            try """
                #!/bin/sh
                for last; do :; done
                echo "$$ $last" >> '\(root)/calls'
                mode=$(cat '\(root)/mode')
                case "$mode $last" in
                  "hang "*) exec sleep 300 ;;
                  "deaf "*) trap '' TERM; while :; do sleep 1; done ;;
                  "slow "*) for i in 1 2 3 4 5 6 7 8 9 10 11 12; do sleep 1; echo "remote: $i" >&2; done ;;
                  "edit:"*upload-pack*) echo mine > '\(work)'/"$(echo "$mode" | cut -d: -f2)" ;;
                  "push-"*receive-pack*)
                    # What somebody does in the worktree meanwhile...
                    case "$mode" in
                      *-edit:*) echo mine > '\(work)'/"${mode#*:}" ;;
                      *-commit) (cd '\(work)' && echo mine > agent.txt && git add agent.txt \
                        && git commit -q -m agent) </dev/null >/dev/null ;;
                      *-switch) git -C '\(work)' switch -q -c other </dev/null >/dev/null ;;
                    esac
                    # ...and how the push ends.
                    case "$mode" in
                      push-denied*) echo "remote: Permission to a/b.git denied to c." >&2; exit 1 ;;
                      push-lands*) /bin/sh -c "$last" ;;
                    esac
                    exec sleep 300 ;;
                esac
                exec /bin/sh -c "$last"
                """.write(toFile: ssh, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh)
            mode("ok")
            git("init", "-q", "--bare", "-b", "main", origin, in: root)
            git("clone", "-q", origin, work, in: root)
            git("remote", "set-url", "origin", "fake:\(origin)")
            commit("base")
            git("push", "-q", "origin", "HEAD:main")
            git("switch", "-q", "-c", "feature")
            commit("feature")
            git("push", "-q", "-u", "origin", "feature")
            moveMain("main-moved")
            try #require(git("rev-list", "--count", "origin/feature..origin/main") == "1")
        }

        deinit { try? FileManager.default.removeItem(atPath: root) }

        var environment: [String: String] {
            var env = ProcessInfo.processInfo.environment
            env["GIT_SSH_COMMAND"] = ssh
            env["GIT_SSH_VARIANT"] = "ssh"
            env["GIT_CONFIG_GLOBAL"] = "/dev/null"
            env["GIT_CONFIG_SYSTEM"] = "/dev/null"
            for role in ["AUTHOR", "COMMITTER"] {
                env["GIT_\(role)_NAME"] = "Test"
                env["GIT_\(role)_EMAIL"] = "test@example.com"
            }
            return env
        }

        /// A short limit only for the command that is meant to meet it: on a
        /// busy machine a healthy git can take seconds to start.
        func manager(fetch: TimeInterval = 120, push: TimeInterval = 120) -> GitManager {
            GitManager(limits: { [root] in
                // Once the remote answers again, nothing is meant to time out.
                (try? String(contentsOfFile: root + "/mode", encoding: .utf8)) == "ok"
                    ? .init() : .init(fetch: fetch, push: push)
            }, environment: environment)
        }

        func mode(_ mode: String) {
            try? mode.write(toFile: root + "/mode", atomically: true, encoding: .utf8)
        }

        /// The fake ssh's calls since the last ``forgetCalls()``.
        var calls: [(pid: pid_t, command: String)] {
            ((try? String(contentsOfFile: root + "/calls", encoding: .utf8)) ?? "")
                .split(separator: "\n").compactMap { line in
                    let parts = line.split(separator: " ", maxSplits: 1)
                    return pid_t(parts[0]).map { ($0, String(parts[1])) }
                }
        }

        func forgetCalls() { try? FileManager.default.removeItem(atPath: root + "/calls") }

        @discardableResult
        func git(_ args: String..., in dir: String? = nil) -> String {
            let output = try? GitProcess.run(["git", "-C", dir ?? work] + args, environment: environment)
            return String(decoding: output?.stdout ?? Data(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func commit(_ name: String) {
            try? name.write(toFile: work + "/\(name).txt", atomically: true, encoding: .utf8)
            git("add", ".")
            git("commit", "-q", "-m", name)
        }

        /// The next time git runs `hook`, somebody commits `agent.txt`.
        func commitOnce(from hook: String) throws {
            let path = work + "/.git/hooks/" + hook
            try FileManager.default.createDirectory(
                atPath: work + "/.git/hooks", withIntermediateDirectories: true)
            try """
                #!/bin/sh
                rm '\(path)'
                unset GIT_REFLOG_ACTION
                echo mine > agent.txt && git add agent.txt && git commit -q -m agent
                """.write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        }

        func read(_ file: String) -> String? { try? String(contentsOfFile: work + "/" + file, encoding: .utf8) }

        /// `main` gains a commit, pushed, while the worktree stays on `feature`.
        func moveMain(_ name: String) {
            git("switch", "-q", "--detach", "origin/main")
            commit(name)
            git("push", "-q", "origin", "HEAD:main")
            git("switch", "-q", "feature")
        }

        var remoteFeature: String { git("rev-parse", "feature", in: origin) }
        var head: String { git("rev-parse", "HEAD") }
        /// Files git leaves when it is ended without the chance to clean up.
        var litter: [String] {
            (FileManager.default.enumerator(atPath: work + "/.git")?.allObjects as? [String] ?? [])
                .filter { $0.hasSuffix(".lock") || $0.contains("tmp_pack") || $0.contains("rebase-") }
        }

        func behind(_ git: GitManager) async -> BaseBehindState {
            await git.behindBase(worktreePath: work, branch: "feature", baseBranch: "main")
        }

        func rebase(_ git: GitManager) async -> RebaseOutcome {
            await git.rebaseOntoBase(worktreePath: work, branch: "feature", baseBranch: "main")
        }

        func merge(_ git: GitManager) async -> RebaseOutcome {
            await git.mergeBaseIntoBranch(worktreePath: work, branch: "feature", baseBranch: "main")
        }
    }

    private func isRunning(_ pid: pid_t) async -> Bool {
        // A moment for the system to collect an orphan.
        for _ in 0..<40 where kill(pid, 0) == 0 { try? await Task.sleep(for: .milliseconds(50)) }
        guard kill(pid, 0) == 0 else { return false }
        #if os(Linux)
        // A container's first process may never collect it: dead all the same.
        let status = (try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8)) ?? ""
        return !status.isEmpty && !status.contains(") Z ")
        #else
        return true
        #endif
    }

    // MARK: - Fetch

    @Test func aSilentFetchIsStoppedOnceWithItsSsh() async throws {
        let repo = try Repo(), git = repo.manager(fetch: 1.5)
        repo.forgetCalls()
        repo.mode("hang")
        guard case .timedOut(let message) = await repo.behind(git) else {
            Issue.record("expected a timeout")
            return
        }
        #expect(message.contains(repo.work) && message.contains("1 s"))
        // One wait: no second fetch, and no `ls-remote` to the same remote.
        #expect(repo.calls.count == 1)
        let ssh = try #require(repo.calls.first)
        #expect(await isRunning(ssh.pid) == false)
        #expect(repo.litter.isEmpty)

        repo.mode("ok")
        #expect(await repo.behind(git) == .behind(1))
        #expect(await repo.rebase(git) == .rebasedAndPushed)
    }

    @Test func sshThatIgnoresSigtermIsKilled() async throws {
        let repo = try Repo()
        repo.forgetCalls()
        repo.mode("deaf")
        guard case .timedOut = await repo.behind(repo.manager(fetch: 1.5)) else {
            Issue.record("expected a timeout")
            return
        }
        let ssh = try #require(repo.calls.first)
        #expect(await isRunning(ssh.pid) == false)
        #expect(repo.litter.isEmpty)
    }

    /// Twelve seconds of work against a limit of 10: what counts is the silence.
    @Test func aSlowFetchThatKeepsTalkingIsLeftAlone() async throws {
        let repo = try Repo()
        repo.mode("slow")
        let started = ContinuousClock.now
        #expect(await repo.behind(repo.manager(fetch: 10)) == .behind(1))
        #expect(ContinuousClock.now - started > .seconds(11))
    }

    @Test func aSilentRemoteStopsCreateWorktreeAtItsFirstQuestion() async throws {
        let repo = try Repo()
        repo.forgetCalls()
        repo.mode("hang")
        await #expect(throws: GitError.self) {
            try await repo.manager(fetch: 1.5).createWorktree(
                repoPath: repo.work, worktreePath: repo.root + "/new", branch: "new")
        }
        #expect(repo.calls.count == 1)
        #expect(!FileManager.default.fileExists(atPath: repo.root + "/new"))
    }

    // MARK: - Local commands

    /// A repo's hook may run long and say nothing; the limit isn't for it.
    @Test func aSilentRebaseIsNotStopped() async throws {
        let repo = try Repo()
        let hook = repo.work + "/.git/hooks/pre-rebase"
        try? FileManager.default.createDirectory(
            atPath: repo.work + "/.git/hooks", withIntermediateDirectories: true)
        try "#!/bin/sh\nsleep 12\n".write(toFile: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        let git = GitManager(limits: { .init(fetch: 10, push: 10) }, environment: repo.environment)
        #expect(await repo.rebase(git) == .rebasedAndPushed)
    }

    // MARK: - Push

    @Test func aPushThatNeverArrivedIsDoneAgain() async throws {
        let repo = try Repo(), git = repo.manager(push: 1.5)
        let before = repo.head
        repo.mode("push-lost")
        guard case .failed(let message) = await repo.rebase(git) else {
            Issue.record("expected a failure")
            return
        }
        #expect(message.contains("git push got no answer"))
        #expect(repo.remoteFeature == before)

        repo.mode("ok")
        #expect(await repo.rebase(git) == .rebasedAndPushed)
        #expect(repo.remoteFeature == repo.head && repo.head != before)
        #expect(await repo.behind(git) == .upToDate)
    }

    @Test func aPushThatDidArriveIsNotDoneAgain() async throws {
        let repo = try Repo(), git = repo.manager(push: 1.5)
        repo.mode("push-lands")
        guard case .failed = await repo.rebase(git) else {
            Issue.record("expected a failure")
            return
        }
        let landed = repo.remoteFeature
        #expect(landed == repo.head)

        repo.mode("ok")
        #expect(await repo.rebase(git) == .alreadyUpToDate)
        #expect(repo.remoteFeature == landed)
    }

    /// Work done after the stopped push is somebody's, so nothing is reset.
    @Test func aCommitMadeAfterAStoppedPushIsKept() async throws {
        let repo = try Repo(), git = repo.manager(push: 1.5)
        repo.mode("push-lost")
        _ = await repo.rebase(git)
        repo.commit("by-hand")
        let mine = repo.head

        repo.mode("ok")
        #expect(await repo.rebase(git) == .outOfSyncWithRemote(.diverged))
        #expect(repo.head == mine)
        repo.git("reset", "-q", "--hard", "HEAD~1")
        // Forgotten for good once it no longer matched.
        #expect(await repo.rebase(git) == .outOfSyncWithRemote(.diverged))
    }

    /// The tree is checked before the fetch and the branch put back after it. An
    /// edit made in between, in a file that putting it back would remove, stops
    /// that; the next clean attempt does it.
    @Test func anEditDuringTheFetchStopsTheTakeBackAndIsKept() async throws {
        let repo = try Repo(), git = repo.manager(push: 1.5)
        repo.mode("push-lost")
        _ = await repo.rebase(git)
        let rewritten = repo.head

        repo.mode("edit:main-moved.txt")
        guard case .failed = await repo.rebase(git) else {
            Issue.record("expected the edit to stop it")
            return
        }
        #expect(repo.read("main-moved.txt") == "mine\n")
        #expect(repo.head == rewritten)
        // While the edit is there, nothing starts.
        repo.mode("ok")
        #expect(await repo.rebase(git) == .dirtyWorktree)
        #expect(repo.read("main-moved.txt") == "mine\n")

        repo.git("checkout", "--", "main-moved.txt")
        #expect(await repo.rebase(git) == .rebasedAndPushed)
        #expect(repo.remoteFeature == repo.head)
    }

    /// In a file both heads agree on, the edit stays and the branch goes back.
    /// The rebase then refuses the edit by itself.
    @Test func anEditElsewhereDuringTheFetchIsKept() async throws {
        let repo = try Repo(), git = repo.manager(push: 1.5)
        let before = repo.head
        repo.mode("push-lost")
        _ = await repo.rebase(git)

        repo.mode("edit:feature.txt")
        guard case .failed = await repo.rebase(git) else {
            Issue.record("expected the edit to stop the rebase")
            return
        }
        #expect(repo.read("feature.txt") == "mine\n")
        #expect(repo.head == before)

        repo.git("checkout", "--", "feature.txt")
        repo.mode("ok")
        #expect(await repo.rebase(git) == .rebasedAndPushed)
    }

    @Test func anEditDuringAStoppedMergePushIsKept() async throws {
        let repo = try Repo(), git = repo.manager(push: 1.5)
        repo.mode("push-lost-edit:main-moved.txt")
        guard case .failed = await repo.merge(git) else {
            Issue.record("expected a failure")
            return
        }
        #expect(repo.read("main-moved.txt") == "mine\n")

        repo.git("checkout", "--", "main-moved.txt")
        repo.mode("ok")
        #expect(await repo.merge(git) == .mergedAndPushed)
        #expect(repo.remoteFeature == repo.head)
    }

    @Test func anEditDuringARefusedPushIsKept() async throws {
        let repo = try Repo(), git = repo.manager()
        repo.mode("push-denied-edit:main-moved.txt")
        guard case .skipped(.pushNotPermitted, _) = await repo.rebase(git) else {
            Issue.record("expected a refusal")
            return
        }
        #expect(repo.read("main-moved.txt") == "mine\n")

        repo.git("checkout", "--", "main-moved.txt")
        repo.mode("ok")
        #expect(await repo.rebase(git) == .rebasedAndPushed)
        #expect(repo.remoteFeature == repo.head)
    }

    /// A commit made while the push runs sits on top of Crow's rewrite. Neither
    /// this attempt nor the next may take it for part of that.
    @Test(arguments: ["push-lost-commit", "push-denied-commit"], [false, true])
    func aCommitMadeDuringAPushIsKept(mode: String, merging: Bool) async throws {
        // Long enough for the commit, on a busy machine.
        let repo = try Repo(), git = repo.manager(push: 10)
        let before = repo.remoteFeature
        repo.mode(mode)
        let first = await merging ? repo.merge(git) : repo.rebase(git)
        switch first {
        case .failed(let message): #expect(mode == "push-lost-commit" && message.contains("got no answer"))
        case .skipped(.pushNotPermitted, _): #expect(mode == "push-denied-commit")
        default: Issue.record("unexpected \(first)")
        }
        let mine = repo.head
        #expect(repo.git("log", "-1", "--format=%s") == "agent")
        #expect(repo.read("agent.txt") == "mine\n")

        repo.mode("ok")
        let next = await merging ? repo.merge(git) : repo.rebase(git)
        #expect(next == .outOfSyncWithRemote(merging ? .ahead : .diverged))
        #expect(repo.head == mine && repo.read("agent.txt") == "mine\n")
        #expect(repo.remoteFeature == before)
    }

    /// The same for a commit made before the push: right after the rebase or the
    /// merge, or between two steps of the rebase. A hook stands in for the
    /// somebody, to hit the moment.
    @Test(arguments: ["post-rewrite", "post-checkout", "post-merge"], ["push-lost", "push-denied"])
    func aCommitMadeDuringTheUpdateIsKept(hook: String, mode: String) async throws {
        let repo = try Repo(), git = repo.manager(push: 1.5)
        let merging = hook == "post-merge"
        // The default backend stops by itself on a commit between its steps.
        if hook == "post-checkout" { repo.git("config", "rebase.backend", "apply") }
        try repo.commitOnce(from: hook)
        repo.mode(mode)
        _ = await merging ? repo.merge(git) : repo.rebase(git)
        let mine = repo.head
        #expect(repo.git("log", "--format=%s").contains("agent"))
        #expect(repo.read("agent.txt") == "mine\n")

        repo.mode("ok")
        let next = await merging ? repo.merge(git) : repo.rebase(git)
        #expect(next == .outOfSyncWithRemote(merging ? .ahead : .diverged))
        #expect(repo.head == mine && repo.read("agent.txt") == "mine\n")
    }

    /// The new branch starts at Crow's commit, but it isn't Crow's to move.
    @Test func aBranchSwitchedToDuringAPushIsLeftAlone() async throws {
        let repo = try Repo(), git = repo.manager()
        repo.mode("push-denied-switch")
        _ = await repo.merge(git)
        #expect(repo.git("branch", "--show-current") == "other")
        #expect(repo.head == repo.git("rev-parse", "feature"))
        #expect(repo.head != repo.remoteFeature)
    }

    @Test(arguments: ["push-lost", "push-lands"])
    func aStoppedMergePushRecovers(mode: String) async throws {
        let repo = try Repo(), git = repo.manager(push: 1.5)
        repo.mode(mode)
        guard case .failed(let message) = await repo.merge(git) else {
            Issue.record("expected a failure")
            return
        }
        #expect(message.contains("git push got no answer"))

        repo.mode("ok")
        #expect(await repo.merge(git) == (mode == "push-lost" ? .mergedAndPushed : .alreadyUpToDate))
        #expect(repo.remoteFeature == repo.head)
        #expect(await repo.behind(git) == .upToDate)
    }

    // MARK: - Clones

    @Test func aSilentRemoteDoesNotHoldUpAnotherClone() async throws {
        let stuck = try Repo(), healthy = try Repo()
        // By path: `git` has the stuck clone's `ssh`.
        healthy.git("remote", "set-url", "origin", healthy.origin)
        let git = stuck.manager(fetch: 600)
        stuck.forgetCalls()
        stuck.mode("hang")
        let waiting = Task { await stuck.behind(git.forClone(at: stuck.work)) }
        while stuck.calls.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await healthy.behind(git.forClone(at: healthy.work)) == .behind(1))
        #expect(kill(stuck.calls[0].pid, 0) == 0)
        // Answer again first: a fetch that fails is followed by an `ls-remote`.
        stuck.mode("ok")
        kill(stuck.calls[0].pid, SIGKILL)
        _ = await waiting.value
    }

    @Test func oneCloneHasOneManager() throws {
        let repo = try Repo(), other = try Repo()
        let linked = repo.root + "/linked"
        repo.git("worktree", "add", "-q", "--detach", linked)
        try FileManager.default.createSymbolicLink(
            atPath: repo.root + "/alias", withDestinationPath: repo.work)
        let git = GitManager()
        let manager = git.forClone(at: repo.work)
        #expect(git.forClone(at: linked) === manager)
        #expect(git.forClone(at: repo.root + "/alias") === manager)
        #expect(git.forClone(at: other.work) !== manager)
        // Nothing to go by: the shared one, as before.
        #expect(git.forClone(at: repo.root) === git)
        #expect(git.forClone(at: repo.root + "/missing") === git)
    }
}

@Suite("GitProcess")
struct GitProcessTests {
    private let environment = ["PATH": "/usr/bin:/bin"]

    /// More than a pipe holds, on each output. Read only after the exit, this
    /// never ended.
    @Test func outputLargerThanAPipeIsRead() throws {
        let output = try GitProcess.run(
            ["sh", "-c", "head -c 300000 /dev/zero; head -c 300000 /dev/zero >&2"], environment: environment)
        #expect(output.end == .exited(0))
        #expect(output.stdout.count == 300_000)
        #expect(output.stderr.count == 300_000)
    }

    @Test func theExitCodeAndBothOutputsComeBack() throws {
        let output = try GitProcess.run(["sh", "-c", "echo out; echo err >&2; exit 3"], environment: environment)
        #expect(output.end == .exited(3))
        #expect(output.stdout == Data("out\n".utf8))
        #expect(output.stderr == Data("err\n".utf8))
    }

    #if canImport(Darwin)
    /// Such as an ssh master that outlives the command. (On Linux Foundation
    /// reports the exit only once every child is gone.)
    @Test func aHelperLeftRunningDoesNotKeepTheCommandOpen() throws {
        let started = ContinuousClock.now
        let output = try GitProcess.run(["sh", "-c", "sleep 20 & echo done"], environment: environment)
        #expect(output.end == .exited(0))
        #expect(output.stdout == Data("done\n".utf8))
        #expect(ContinuousClock.now - started < .seconds(10))
    }
    #endif

    #if os(Linux)
    /// The command names its own pipes, so what other tests have open at the
    /// same time doesn't count.
    @Test(arguments: ["exit 0", "exec sleep 300"])
    func noPipeStaysOpenAfterTheCommand(ending: String) async throws {
        let output = try GitProcess.run(
            ["sh", "-c", "readlink /proc/self/fd/1 /proc/self/fd/2; \(ending)"],
            environment: environment, silenceLimit: ending == "exit 0" ? nil : 2)
        let pipes = String(decoding: output.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
        try #require(pipes.count == 2 && pipes.allSatisfy { $0.hasPrefix("pipe:") })

        func stillOpen() -> [String] {
            let fds = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? []
            return fds.compactMap { try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/" + $0) }
                .filter(pipes.contains)
        }
        // Foundation lets go on a thread of its own.
        for _ in 0..<100 where !stillOpen().isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(stillOpen().isEmpty)
    }
    #endif

    @Test func theProgressMeterIsLeftOutOfAnError() {
        let stderr = "remote: Enumerating objects: 5, done.        \n"
            + "remote: Counting objects:  50% (1/2)        \rremote: Counting objects: 100% (2/2), done.        \n"
            + "Receiving objects:  10% (1/10)\rReceiving objects:  40% (4/10), 1.00 MiB | 2.00 MiB/s\rfatal: early EOF\n"
            + "Delta compression using up to 12 threads\n"
            + "Total 3 (delta 0), reused 0 (delta 0), pack-reused 0 (from 0)\n"
            + "remote: Total 3 (delta 1), reused 2 (delta 1), pack-reused 0 (from 0)        \n"
            + "remote: Permission to a/b.git denied to c.\r\n"
            + "error: 404\n"
            + "fatal: unable to access 'https://x/': The requested URL returned error: 500\n"
        #expect(GitProcess.withoutProgress(stderr) == """
            fatal: early EOF
            remote: Permission to a/b.git denied to c.
            error: 404
            fatal: unable to access 'https://x/': The requested URL returned error: 500

            """)
    }
}
