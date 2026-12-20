import Foundation
import Testing
@testable import CrowGit

/// `GitManager.baseBehindSince` (crow#1811): how long a PR head has gone
/// without its base's newer commits. Real `git` against throwaway repos (a
/// bare `origin` and a clone), with commit dates pinned through
/// `GIT_COMMITTER_DATE` so the answer is exact. Needs `git` on PATH.
@Suite("GitManager.baseBehindSince (crow#1811)")
struct BaseBehindSinceTests {

    // MARK: - Harness

    private static let day: TimeInterval = 86_400
    /// A fixed "now" far enough in the past that no real clock matters.
    private static let now = Date(timeIntervalSince1970: 1_766_000_000)

    @discardableResult
    private func git(_ args: [String], in dir: String? = nil, date: Date? = nil) -> (code: Int32, out: String) {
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
        if let date {
            let stamp = "@\(Int(date.timeIntervalSince1970)) +0000"
            env["GIT_AUTHOR_DATE"] = stamp
            env["GIT_COMMITTER_DATE"] = stamp
        }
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

    /// Commit a new file on the current branch at `date`.
    private func commit(_ name: String, in work: String, at date: Date) {
        try? "\(name)\n".write(
            toFile: (work as NSString).appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
        git(["add", "."], in: work)
        git(["commit", "-m", name], in: work, date: date)
    }

    /// `origin` (bare) + a `work` clone: `main` has one commit at `baseAt`, and
    /// `feature` branches from it with one commit at `featureAt`. Both pushed.
    private func makeRepo(baseAt: Date, featureAt: Date) -> (root: String, work: String)? {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("base-behind-since-\(UUID().uuidString)")
        let remote = (root as NSString).appendingPathComponent("origin.git")
        let work = (root as NSString).appendingPathComponent("work")
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        guard git(["init", "--bare", "-b", "main", remote]).code == 0 else { return nil }
        guard git(["clone", remote, work]).code == 0 else { return nil }
        commit("base", in: work, at: baseAt)
        guard git(["push", "-u", "origin", "main"], in: work).code == 0 else { return nil }
        git(["switch", "-c", "feature"], in: work)
        commit("feature", in: work, at: featureAt)
        guard git(["push", "-u", "origin", "feature"], in: work).code == 0 else { return nil }
        return (root, work)
    }

    /// Commit on `main` at each date, push, then go back to `feature` and
    /// fetch, so `origin/main` is what `behindBase` would have fetched.
    private func advanceMain(_ work: String, at dates: [Date]) {
        git(["switch", "main"], in: work)
        for (i, date) in dates.enumerated() { commit("main-\(i)", in: work, at: date) }
        git(["push", "origin", "main"], in: work)
        git(["switch", "feature"], in: work)
        git(["fetch", "origin"], in: work)
    }

    private func probe(_ work: String) async -> BaseBehindSince {
        await GitManager().baseBehindSince(worktreePath: work, branch: "feature", baseBranch: "main")
    }

    // MARK: - Tests

    @Test func theOldestBaseCommitTheHeadLacksDatesIt() async throws {
        try #require(gitAvailable())
        let now = Self.now
        guard let (root, work) = makeRepo(baseAt: now - 40 * Self.day, featureAt: now - 39 * Self.day)
        else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }

        advanceMain(work, at: [now - 20 * Self.day, now - 10 * Self.day, now - 1 * Self.day])
        #expect(await probe(work) == .since(now - 20 * Self.day))
    }

    @Test func aHeadWithEveryBaseCommitIsNotBehind() async throws {
        try #require(gitAvailable())
        let now = Self.now
        guard let (root, work) = makeRepo(baseAt: now - 40 * Self.day, featureAt: now - 39 * Self.day)
        else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }

        #expect(await probe(work) == .notBehind)
    }

    /// The case the merge-base's own date gets wrong: the base sat quiet for a
    /// month, the PR branched from it yesterday, and the base moved today. The
    /// PR has gone without base commits for hours, not a month.
    @Test func aQuietBaseDoesNotMakeAYoungPRLookOld() async throws {
        try #require(gitAvailable())
        let now = Self.now
        guard let (root, work) = makeRepo(baseAt: now - 30 * Self.day, featureAt: now - 1 * Self.day)
        else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }

        advanceMain(work, at: [now - 3600])
        #expect(await probe(work) == .since(now - 3600))
    }

    /// A branch merged into the base keeps its commits' own dates. Only the
    /// base's first-parent line counts: the merge landed yesterday, so the PR
    /// has gone a day without it, however old the merged commit is.
    @Test func aMergedBranchsOldCommitDoesNotCount() async throws {
        try #require(gitAvailable())
        let now = Self.now
        guard let (root, work) = makeRepo(baseAt: now - 40 * Self.day, featureAt: now - 39 * Self.day)
        else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }

        git(["switch", "-c", "side", "main"], in: work)
        commit("side", in: work, at: now - 35 * Self.day)
        git(["switch", "main"], in: work)
        git(["merge", "--no-ff", "-m", "merge side", "side"], in: work, date: now - 1 * Self.day)
        git(["push", "origin", "main"], in: work)
        git(["switch", "feature"], in: work)
        git(["fetch", "origin"], in: work)

        #expect(await probe(work) == .since(now - 1 * Self.day))
    }

    @Test func aMissingRefIsUnknownNotOld() async throws {
        try #require(gitAvailable())
        let now = Self.now
        guard let (root, work) = makeRepo(baseAt: now - 40 * Self.day, featureAt: now - 39 * Self.day)
        else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }

        let state = await GitManager().baseBehindSince(
            worktreePath: work, branch: "feature", baseBranch: "no-such-base")
        guard case .unknown = state else {
            Issue.record("expected .unknown, got \(state)")
            return
        }
    }

    /// A fork head is read from the Crow-owned ref `behindBase` fetched it
    /// into, never from `origin`.
    @Test func aForkHeadIsReadFromItsCrowOwnedRef() async throws {
        try #require(gitAvailable())
        let now = Self.now
        guard let (root, work) = makeRepo(baseAt: now - 40 * Self.day, featureAt: now - 39 * Self.day)
        else { Issue.record("setup failed"); return }
        defer { try? FileManager.default.removeItem(atPath: root) }

        advanceMain(work, at: [now - 12 * Self.day])
        git(["update-ref", GitManager.forkHeadRef(branch: "fork-feature"), "feature"], in: work)
        let state = await GitManager().baseBehindSince(
            worktreePath: work, branch: "fork-feature", baseBranch: "main",
            head: .fork(url: "https://example.invalid/fork.git", nameWithOwner: "someone/fork", expectedOid: ""))
        #expect(state == .since(now - 12 * Self.day))
    }

    // MARK: - Parse

    @Test func parseTakesTheLastLineAndRejectsGarbage() {
        #expect(GitManager.parseBaseBehindSince(logOutput: "") == .notBehind)
        #expect(GitManager.parseBaseBehindSince(logOutput: "\n\n") == .notBehind)
        #expect(GitManager.parseBaseBehindSince(logOutput: "300\n200\n100\n")
            == .since(Date(timeIntervalSince1970: 100)))
        guard case .unknown = GitManager.parseBaseBehindSince(logOutput: "300\nnot-a-date\n") else {
            Issue.record("garbage should be .unknown")
            return
        }
    }
}
