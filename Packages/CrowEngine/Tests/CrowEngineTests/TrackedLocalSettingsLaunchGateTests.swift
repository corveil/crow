import Foundation
import Testing
import CrowCore
import CrowGit
@testable import CrowEngine

/// CROW-1785: every launch path goes through `prepareWorktreeForAgentLaunch`,
/// and step 4 of that gate hides Crow's `.claude/settings.local.json` writes
/// from git when the repo tracks the file. These drive the gate itself against
/// a real repo, so dropping the call from the gate fails here. The git
/// mechanics are covered by CrowGit's `TrackedLocalSettingsTests`.
@Suite("Tracked settings.local.json launch gate (CROW-1785)")
struct TrackedLocalSettingsLaunchGateTests {

    @discardableResult
    private func git(_ args: [String], in dir: String) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git", "-C", dir] + args
        var env = ProcessInfo.processInfo.environment
        env["GIT_AUTHOR_NAME"] = "Test"; env["GIT_AUTHOR_EMAIL"] = "test@example.com"
        env["GIT_COMMITTER_NAME"] = "Test"; env["GIT_COMMITTER_EMAIL"] = "test@example.com"
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"; env["GIT_CONFIG_SYSTEM"] = "/dev/null"
        env["XDG_CONFIG_HOME"] = "/nonexistent-crow-test-xdg"
        p.environment = env
        p.standardOutput = Pipe(); p.standardError = Pipe()
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private func gitOutput(_ args: [String], in dir: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git", "-C", dir] + args
        let out = Pipe()
        p.standardOutput = out; p.standardError = Pipe()
        try? p.run()
        p.waitUntilExit()
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    /// A repo whose first commit tracks `.claude/settings.local.json`.
    private func makeTrackingRepo() throws -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("tracked-settings-gate-\(UUID().uuidString)")
        let claude = (dir as NSString).appendingPathComponent(".claude")
        try FileManager.default.createDirectory(atPath: claude, withIntermediateDirectories: true)
        try "{}\n".write(
            toFile: (claude as NSString).appendingPathComponent("settings.local.json"),
            atomically: true, encoding: .utf8)
        try #require(git(["init", "-q", "-b", "main"], in: dir) == 0)
        try #require(git(["add", "-f", "."], in: dir) == 0)
        try #require(git(["commit", "-q", "-m", "base"], in: dir) == 0)
        return dir
    }

    private func isSkipWorktree(_ dir: String) -> Bool {
        gitOutput(["ls-files", "-v", "--", TrackedLocalSettings.relativePath], in: dir).hasPrefix("S ")
    }

    private func runGate(_ kind: SessionKind, _ dir: String) {
        SessionService.prepareWorktreeForAgentLaunch(
            agentKind: .claudeCode, sessionKind: kind, sessionID: UUID(),
            worktreePath: dir, ownership: .empty)
    }

    @Test func gateProtectsWorkAndJobSessions() throws {
        for kind: SessionKind in [.work, .job] {
            let dir = try makeTrackingRepo()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            #expect(!isSkipWorktree(dir))
            runGate(kind, dir)
            #expect(isSkipWorktree(dir), "gate should protect a \(kind) session")
        }
    }

    /// A bit a git operation dropped is set again on the next launch.
    @Test func gateReappliesADroppedBit() throws {
        let dir = try makeTrackingRepo()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        runGate(.work, dir)
        #expect(git(["update-index", "--no-skip-worktree", "--", TrackedLocalSettings.relativePath], in: dir) == 0)
        #expect(!isSkipWorktree(dir))
        runGate(.work, dir)
        #expect(isSkipWorktree(dir))
    }

    /// A review clone never commits or rebases; a Manager runs in the dev root.
    @Test func gateLeavesReviewAndManagerSessionsAlone() throws {
        for kind: SessionKind in [.review, .manager] {
            let dir = try makeTrackingRepo()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            runGate(kind, dir)
            #expect(!isSkipWorktree(dir), "gate should leave a \(kind) session alone")
            #expect(AgentLaunchController.protectTrackedLocalSettingsIfNeeded(
                sessionKind: kind, worktreePath: dir) == nil)
        }
    }

    @Test func gateIsANoOpWhenTheRepoDoesNotTrackTheFile() throws {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("untracked-settings-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try #require(git(["init", "-q", "-b", "main"], in: dir) == 0)
        #expect(AgentLaunchController.protectTrackedLocalSettingsIfNeeded(
            sessionKind: .work, worktreePath: dir) == .notTracked)
    }
}
