import Foundation
import Testing
@testable import CrowGit

/// `GitManager.mergeConflictsWithBase` (crow#1972): whether a PR that is
/// behind also conflicts, asked of git. Real `git` in a throwaway repo whose
/// `origin/*` refs are set by hand, since the probe fetches nothing. Needs git
/// 2.38 or later on PATH.
@Suite("GitManager.mergeConflictsWithBase (crow#1972)")
struct MergeConflictsWithBaseTests {
    @discardableResult
    private func git(_ args: [String], in dir: String) -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git", "-C", dir, "-c", "user.name=Test", "-c", "user.email=test@example.com",
                       "-c", "commit.gpgsign=false"] + args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try? p.run()
        p.waitUntilExit()
        return (p.terminationStatus,
                String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
    }

    private func write(_ files: [String], _ text: String, in dir: String) {
        for file in files {
            let path = (dir as NSString).appendingPathComponent(file)
            try? FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try? "\(text)\n".write(toFile: path, atomically: false, encoding: .utf8)
        }
        git(["add", "."], in: dir)
        git(["commit", "-q", "-m", text], in: dir)
    }

    /// `main` and `feature` each change one set of files after their fork point.
    private func makeRepo(base: [String], main: [String], feature: [String]) throws -> String {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("crow-1972-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try #require(git(["init", "-q", "-b", "main"], in: dir).code == 0)
        write(base, "base", in: dir)
        git(["switch", "-q", "-c", "feature"], in: dir)
        write(feature, "feature", in: dir)
        git(["switch", "-q", "main"], in: dir)
        write(main, "main", in: dir)
        git(["update-ref", "refs/remotes/origin/main", "main"], in: dir)
        git(["update-ref", "refs/remotes/origin/feature", "feature"], in: dir)
        return dir
    }

    private func probe(_ dir: String, branch: String = "feature", head: HeadRemote = .origin) async -> BaseConflictState {
        await GitManager().mergeConflictsWithBase(worktreePath: dir, branch: branch, baseBranch: "main", head: head)
    }

    @Test func separateFilesMergeCleanAndTheWorktreeIsUntouched() async throws {
        let dir = try makeRepo(base: ["a.txt"], main: ["m.txt"], feature: ["f.txt"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let before = git(["rev-parse", "HEAD", "origin/feature"], in: dir).out
        #expect(await probe(dir) == .clean)
        #expect(git(["status", "--porcelain"], in: dir).out.isEmpty)
        #expect(git(["rev-parse", "HEAD", "origin/feature"], in: dir).out == before)
    }

    @Test func theSameLinesConflict() async throws {
        let dir = try makeRepo(base: ["a.txt"], main: ["a.txt"], feature: ["a.txt"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        #expect(await probe(dir) == .conflicts)
    }

    /// Enough conflicted paths to overfill a 64 KB pipe that is only read once
    /// git exits.
    @Test func aLongConflictListDoesNotHang() async throws {
        let deep = (0..<3).map { _ in String(repeating: "d", count: 200) }.joined(separator: "/")
        let files = (0..<100).map { "\(deep)/\($0)-" + String(repeating: "x", count: 150) }
        let dir = try makeRepo(base: files, main: files, feature: files)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        #expect(await probe(dir) == .conflicts)
    }

    @Test func aForkHeadIsReadFromItsOwnRef() async throws {
        let dir = try makeRepo(base: ["a.txt"], main: ["a.txt"], feature: ["a.txt"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        git(["update-ref", GitManager.forkHeadRef(branch: "feature"), "feature"], in: dir)
        git(["update-ref", "-d", "refs/remotes/origin/feature"], in: dir)
        #expect(await probe(dir, head: .fork(url: "u", nameWithOwner: "o/n", expectedOid: "")) == .conflicts)
    }

    @Test func aMissingRefIsNoAnswer() async throws {
        let dir = try makeRepo(base: ["a.txt"], main: ["m.txt"], feature: ["f.txt"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        guard case .unknown = await probe(dir, branch: "gone") else {
            Issue.record("expected .unknown: merge-tree exits 1 here, as it does for a conflict")
            return
        }
    }
}
