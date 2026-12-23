import Foundation
import Testing
@testable import CrowEngine

/// crow#1834: `ChildSpawnFetchGate` runs spawn-child's fetches one at a time
/// per clone, and never lets one stuck fetch hold the queue.
@Suite("Spawn child: fetch gate (crow#1834)")
struct ChildSpawnFetchGateTests {
    /// A fetch stuck on a dead connection is stopped at the limit, its spawn
    /// gets a failure that says so, and the fetch queued behind it runs.
    @Test func aFetchThatHangsIsStoppedAndTheNextOneGoesAhead() async {
        let gate = ChildSpawnFetchGate(retryDelayNanoseconds: 0, limitNanoseconds: 300_000_000)
        let seen = HangLog()
        let git: WorktreeSessionSettings.Git = { args, _ in
            if args.last == "stuck" {
                // Twenty seconds, unless its task is cancelled.
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                seen.ended(cancelled: Task.isCancelled)
                return .success("")
            }
            return .success("fetched")
        }
        let started = Date()
        let stuck = Task { await gate.fetch(["fetch", "origin", "stuck"], in: "/clone", git: git) }
        // Queued behind it, in the same clone.
        try? await Task.sleep(nanoseconds: 50_000_000)
        let next = Task { await gate.fetch(["fetch", "origin"], in: "/clone", git: git) }

        let stuckResult = await stuck.value
        let nextResult = await next.value
        guard case .failure(let error) = stuckResult else {
            Issue.record("the stuck fetch should fail")
            return
        }
        #expect(error.description.contains("didn't finish within 1s, so it was stopped"))
        #expect(error.description.contains("run `git fetch origin stuck` in /clone yourself"))
        #expect(nextResult == .success("fetched"))
        // Well short of the stuck fetch's twenty seconds.
        #expect(Date().timeIntervalSince(started) < 10)
        // Its task was cancelled, which kills a live git.
        #expect(await seen.waitForEnd() == true)
    }

    /// A fetch that answers in time is returned as it is.
    @Test func aFetchWithinTheLimitIsReturnedAsItIs() async {
        let gate = ChildSpawnFetchGate(retryDelayNanoseconds: 0, limitNanoseconds: 5_000_000_000)
        let result = await gate.fetch(["fetch", "origin"], in: "/clone") { _, _ in
            .failure(StartWorkIOError("git exited 128: fatal: Could not read from remote repository."))
        }
        #expect(result == .failure(StartWorkIOError("git exited 128: fatal: Could not read from remote repository.")))
    }

    /// The live git a cancelled fetch runs is killed, not left running.
    @Test func cancellingARunWithKillOnCancelStopsItsProcess() async {
        let started = Date()
        let run = Task { await StartWorkProcess.run(["sleep", "30"], cwd: nil, killOnCancel: true) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        run.cancel()
        let result = await run.value
        #expect(result.exitCode != 0)
        #expect(Date().timeIntervalSince(started) < 15)
    }

    /// A cancelled fetch over SSH stops the `ssh` git started too. A SIGTERM
    /// to git alone leaves it running; `Process.terminate()` stops both.
    @Test func cancellingAFetchOverSSHStopsTheSSHItStarted() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-1834-ssh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pidFile = dir.appendingPathComponent("ssh.pid").path
        let stub = dir.appendingPathComponent("stub-ssh").path
        // A stand-in for an ssh stuck on a dead connection.
        try "#!/bin/sh\necho $$ > '\(pidFile)'\nexec sleep 30\n".write(toFile: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub)
        let repo = dir.appendingPathComponent("clone").path
        #expect(await StartWorkProcess.run(["git", "init", "-q", repo], cwd: nil).exitCode == 0)

        let started = Date()
        // Through the run's own environment, which wins over what it
        // inherits: git prefers GIT_SSH_COMMAND to core.sshCommand, so one
        // set in the caller's shell would skip a stand-in given as config.
        let run = Task {
            await StartWorkProcess.run(
                ["git", "fetch", "ssh://example.invalid/r.git"],
                env: ["GIT_TERMINAL_PROMPT": "0", "GIT_SSH_COMMAND": stub, "GIT_SSH_VARIANT": "ssh"],
                cwd: repo, killOnCancel: true)
        }
        var sshPid: pid_t = 0
        for _ in 0..<100 where sshPid == 0 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            let text = (try? String(contentsOfFile: pidFile, encoding: .utf8)) ?? ""
            sshPid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }
        #expect(sshPid > 0)
        run.cancel()
        let result = await run.value
        #expect(result.exitCode != 0)
        #expect(Date().timeIntervalSince(started) < 20)

        // Gone, not left behind (a moment to be reaped once git is gone).
        var alive = sshPid > 0
        for _ in 0..<50 where alive {
            alive = kill(sshPid, 0) == 0
            if alive { try? await Task.sleep(nanoseconds: 100_000_000) }
        }
        if alive { kill(sshPid, SIGKILL) }
        #expect(!alive)
    }
}

/// Whether the stuck fetch ended, and whether it was cancelled.
private actor HangLog {
    private var cancelled: Bool?

    nonisolated func ended(cancelled: Bool) {
        Task { await self.record(cancelled) }
    }

    private func record(_ value: Bool) { cancelled = value }

    /// Waits up to ten seconds for the stuck fetch to end.
    func waitForEnd() async -> Bool? {
        for _ in 0..<100 {
            if let cancelled { return cancelled }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return cancelled
    }
}
