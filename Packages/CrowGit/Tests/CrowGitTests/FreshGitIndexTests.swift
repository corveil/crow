import Foundation
import Testing
@testable import CrowGit

/// Real git against throwaway repos. The index's time is set by hand, so its
/// file always shares its second, and `now` stands in for the clock. Every repo
/// has `core.trustctime` off: with it on, git can also see a planted edit by a
/// change time the test can't set. `settle` therefore skips that check.
@Suite("FreshGitIndex")
struct FreshGitIndexTests {
    private let root = NSTemporaryDirectory() + "fresh-index-\(UUID().uuidString)"

    @discardableResult
    private func git(_ args: [String], in dir: String) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git", "-C", dir] + args
        var env = ProcessInfo.processInfo.environment
        for who in ["AUTHOR", "COMMITTER"] {
            env["GIT_\(who)_NAME"] = "Test"; env["GIT_\(who)_EMAIL"] = "test@example.com"
        }
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"; env["GIT_CONFIG_SYSTEM"] = "/dev/null"
        p.environment = env
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0, "git \(args)")
        return String(decoding: data, as: UTF8.self)
    }

    /// Without `--no-optional-locks`, `git status` would rewrite the index.
    private func status(_ dir: String) throws -> String {
        try git(["--no-optional-locks", "status", "--porcelain"], in: dir)
    }

    private func modified(_ path: String) throws -> timespec {
        var st = stat()
        try #require(lstat(path, &st) == 0)
        #if canImport(Darwin)
        return st.st_mtimespec
        #else
        return st.st_mtim
        #endif
    }

    private func setModified(_ path: String, _ seconds: Int, _ nanoseconds: Int) throws {
        let time = timespec(tv_sec: seconds, tv_nsec: nanoseconds)
        try #require(utimensat(AT_FDCWD, path, [time, time], 0) == 0)
    }

    /// Overwrite in place, as an editor or a script would: same file, same size.
    private func edit(_ path: String) throws {
        let file = try #require(FileHandle(forWritingAtPath: path))
        try file.write(contentsOf: Data("two\n".utf8))
        try file.close()
    }

    /// A repo with `a.txt` and `b/c.txt`.
    private func makeRepo(initArgs: [String] = []) throws -> String {
        let repo = root + "/repo"
        try FileManager.default.createDirectory(atPath: repo + "/b", withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"] + initArgs, in: repo)
        try git(["config", "core.trustctime", "false"], in: repo)
        try Data("one\n".utf8).write(to: URL(fileURLWithPath: repo + "/a.txt"))
        try Data("one\n".utf8).write(to: URL(fileURLWithPath: repo + "/b/c.txt"))
        try git(["add", "."], in: repo)
        try git(["commit", "-qm", "one"], in: repo)
        return repo
    }

    /// Put the index in `a.txt`'s second, as a fast checkout does. Returns that second.
    @discardableResult
    private func makeRacy(_ checkout: String) throws -> Int {
        let files = try ["/a.txt", "/b/c.txt"].map { try modified(checkout + $0) }
        let second = try #require(files.map(\.tv_sec).max())
        let last = try #require(files.filter { $0.tv_sec == second }.map(\.tv_nsec).max())
        try setModified(try indexPath(checkout), second, last + 1)
        return second
    }

    private func indexPath(_ checkout: String) throws -> String {
        try #require(FreshGitIndex.indexPath(checkout: checkout))
    }

    private func after(_ second: Int) -> (String) -> timespec? {
        { _ in timespec(tv_sec: second + 2, tv_nsec: 0) }
    }

    private func settle(_ checkout: String, now: (String) -> timespec? = FreshGitIndex.fileSystemTime) -> FreshGitIndex.Outcome {
        FreshGitIndex.settle(checkout: checkout, now: now, gitComparesAll: { _ in true })
    }

    enum Form: CaseIterable { case plain, linkedWorktree, version4, skipWorktreeBit, sha256, sparse }

    private func makeCheckout(_ form: Form) throws -> String {
        let repo = try makeRepo(initArgs: form == .sha256 ? ["--object-format=sha256"] : [])
        switch form {
        case .plain, .sha256: break
        case .linkedWorktree:
            try git(["worktree", "add", "-q", root + "/linked", "-b", "b"], in: repo)
            return root + "/linked"
        case .version4: try git(["update-index", "--index-version", "4"], in: repo)
        case .skipWorktreeBit: try git(["update-index", "--skip-worktree", "b/c.txt"], in: repo)
        case .sparse:
            try FileManager.default.createDirectory(atPath: repo + "/far", withIntermediateDirectories: true)
            try Data("one\n".utf8).write(to: URL(fileURLWithPath: repo + "/far/d.txt"))
            try git(["add", "."], in: repo)
            try git(["commit", "-qm", "two"], in: repo)
            try git(["sparse-checkout", "set", "--cone", "--sparse-index", "b"], in: repo)
        }
        return repo
    }

    /// The index moves to the next second and its contents don't. Git reads no
    /// file then, which shows as an edit it can't see: one that keeps the
    /// file's size and time. An edit that gets a later time still shows.
    @Test(arguments: Form.allCases)
    func settles(_ form: Form) throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let checkout = try makeCheckout(form)
        let second = try makeRacy(checkout), index = try indexPath(checkout)
        let contents = FileManager.default.contents(atPath: index)

        #expect(settle(checkout, now: after(second)) == .settled)
        #expect(try modified(index).tv_sec == second + 1)
        #expect(FileManager.default.contents(atPath: index) == contents)
        #expect(try status(checkout).isEmpty)
        #expect(settle(checkout, now: after(second)) == .nothingToDo)

        let file = checkout + "/a.txt", time = try modified(file)
        try edit(file)
        try setModified(file, time.tv_sec, time.tv_nsec)
        #expect(try status(checkout).isEmpty, "git read a file it had no reason to")
        try setModified(file, second + 1, 0)
        #expect(try status(checkout) == " M a.txt\n")
    }

    /// A same-size edit in the index's own second is why git reads the files.
    /// Crow sees it by its nanoseconds and leaves the index alone.
    @Test func anEditInTheIndexSecondStillShows() throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = try makeRepo(), index = try indexPath(repo), file = repo + "/a.txt"
        let second = try makeRacy(repo), time = try modified(index)
        try edit(file)
        try setModified(file, try modified(repo + "/b/c.txt").tv_sec, 999_999_999)

        #expect(settle(repo, now: after(second)) == .left("a file changed after git wrote it"))
        #expect(try modified(index).tv_nsec == time.tv_nsec)
        #expect(try modified(index).tv_sec == second)
        #expect(try status(repo) == " M a.txt\n")

        // What moving the index anyway would do.
        try setModified(index, second + 1, 0)
        #expect(try status(repo).isEmpty)
    }

    /// An edit that puts the file's time back is told by its change time.
    @Test func anEditWithItsTimePutBackStillShows() async throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = try makeRepo(), file = repo + "/a.txt"
        let second = try makeRacy(repo), time = try modified(file)
        try await Task.sleep(nanoseconds: 50_000_000)  // past the file system's own tick
        try edit(file)
        try setModified(file, time.tv_sec, time.tv_nsec)
        #expect(settle(repo, now: after(second)) == .left("a file changed after git wrote it"))
        #expect(try status(repo) == " M a.txt\n")
    }

    /// The files are looked at only after the index's second is over, so what
    /// was written during the wait counts.
    @Test func anEditDuringTheWaitStillShows() throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = try makeRepo(), file = repo + "/a.txt"
        let second = try makeRacy(repo)
        let calls = Counter()
        let outcome = settle(repo) { _ in
            guard calls.next() == 1 else { return timespec(tv_sec: second + 1, tv_nsec: 1) }
            try? self.edit(file)
            try? self.setModified(file, second, 999_999_999)
            return timespec(tv_sec: second, tv_nsec: 999_999_999)
        }
        #expect(calls.count == 2)
        #expect(outcome == .left("a file changed after git wrote it"))
        #expect(try status(repo) == " M a.txt\n")
    }

    /// A clock that never leaves the index's second (a network drive's may
    /// trail) leaves the index alone.
    @Test func aSecondThatNeverEndsIsLeft() throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = try makeRepo()
        let second = try makeRacy(repo)
        let outcome = settle(repo) { _ in timespec(tv_sec: second, tv_nsec: 999_999_999) }
        #expect(outcome == .left("its index is too new"))
        #expect(try modified(try indexPath(repo)).tv_sec == second)
    }

    /// Whole-second times can't tell an edit from the checkout.
    @Test func wholeSecondTimesAreLeft() throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = try makeRepo(), index = try indexPath(repo)
        let second = try modified(repo + "/a.txt").tv_sec + 100
        for file in ["/a.txt", "/b/c.txt"] { try setModified(repo + file, second, 0) }
        try git(["update-index", "--refresh"], in: repo)
        try setModified(index, second, 0)
        #expect(settle(repo, now: after(second))
            == .left("the times of a file and the index are too close to tell"))
        #expect(try modified(index).tv_sec == second)
    }

    /// Extensions that keep entries elsewhere, or judge more than entries.
    @Test(arguments: ["--split-index", "--force-untracked-cache"])
    func otherFormsAreLeft(option: String) throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = try makeRepo()
        try git(["update-index", option], in: repo)
        let second = try makeRacy(repo)
        #expect(settle(repo, now: after(second))
            == .left("its index has a form Crow doesn't read"))
        #expect(try modified(try indexPath(repo)).tv_sec == second)
    }

    /// A folder moved away, edited and moved back: its files keep their inodes
    /// and change times, so only the missing file gives it away.
    @Test func anEditInAFolderMovedAwayStillShows() throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = try makeRepo(), index = try indexPath(repo)
        let second = try makeRacy(repo)
        try FileManager.default.moveItem(atPath: repo + "/b", toPath: root + "/away")
        try edit(root + "/away/c.txt")
        try setModified(root + "/away/c.txt", second, 999_999_999)

        #expect(settle(repo, now: after(second)) == .left("a file is missing or can't be looked at"))
        #expect(try status(repo) == " D b/c.txt\n")
        try FileManager.default.moveItem(atPath: root + "/away", toPath: repo + "/b")
        #expect(try status(repo) == " M b/c.txt\n")

        // What moving the index anyway would do.
        try setModified(index, second + 1, 0)
        #expect(try status(repo).isEmpty)
    }

    /// With either setting git can't tell a file put in place later, with its
    /// time kept, from the one it recorded.
    @Test(arguments: [nil, ["core.trustctime", "false"], ["core.checkStat", "minimal"]])
    func aGitThatComparesLessIsLeft(setting: [String]?) throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = try makeRepo()
        try git(["config", "--unset", "core.trustctime"], in: repo)
        if let setting { try git(["config"] + setting, in: repo) }
        let second = try makeRacy(repo)
        #expect(FreshGitIndex.settle(checkout: repo, now: after(second))
            == (setting == nil ? .settled : .left("git is set to compare less of each file, or can't say")))
        #expect(try modified(try indexPath(repo)).tv_sec == (setting == nil ? second + 1 : second))
    }

    /// A network drive answers from a cache: another machine's edit in the
    /// index's second can't be seen there, so nothing is settled.
    @Test func anythingButALocalDiskIsLeft() throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = try makeRepo(), second = try makeRacy(repo)
        #expect(FreshGitIndex.settle(
            checkout: repo, now: after(second), gitComparesAll: { _ in true }, isOnLocalDisk: { _ in false })
            == .left("it isn't on a disk Crow knows to be this machine's"))
        #expect(try modified(try indexPath(repo)).tv_sec == second)

        #expect(FreshGitIndex.isOnLocalDisk(repo))
        #if canImport(Darwin)
        #expect(!FreshGitIndex.isOnLocalDisk("/dev"))
        #else
        #expect(!FreshGitIndex.isOnLocalDisk("/proc"))
        #endif
        #expect(!FreshGitIndex.isOnLocalDisk(root + "/none"))
    }

    /// A git that hangs, here on a config it includes, is stopped.
    @Test func aHungGitIsStopped() throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = try makeRepo()
        try hangGit(in: repo)
        #expect(!FreshGitIndex.gitComparesAll(checkout: repo, limit: 0.5))
    }

    /// More hung checkouts than Swift has shared threads, and its tasks still
    /// run. Each priority has its own threads, so this looks at both that settling
    /// could take.
    @Test func settlingLeavesSwiftsThreadsFree() async throws {
        let repo = try makeRepo(), pipe = try hangGit(in: repo)
        // Let git go in the end, or it would outlive the test. Should the
        // threads all be taken, that is after 20 s, and the test fails. Dispatch
        // has none left either then, so this takes a thread of its own.
        Thread.detachNewThread { Thread.sleep(forTimeInterval: 20); self.release(pipe) }
        defer { try? FileManager.default.removeItem(atPath: root) }
        for _ in 0..<ProcessInfo.processInfo.activeProcessorCount * 2 { FreshGitIndex.settleSoon(checkout: repo) }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let asked = Date()
        for priority in [TaskPriority.high, .medium] { await Task.detached(priority: priority) {}.value }
        #expect(Date().timeIntervalSince(asked) < 10)
        release(pipe)
    }

    /// Make git wait for ever whenever it reads the config of `repo`.
    @discardableResult
    private func hangGit(in repo: String) throws -> String {
        let pipe = root + "/config-that-never-comes"
        try #require(mkfifo(pipe, 0o600) == 0)
        try git(["config", "include.path", pipe], in: repo)
        return pipe
    }

    /// End that: each git waiting for `pipe` reads an empty file. One round
    /// doesn't reach them all, so this goes on until none has come for a while.
    private func release(_ pipe: String) {
        var quiet = 0
        while quiet < 10 {
            let fd = open(pipe, O_WRONLY | O_NONBLOCK)  // fails when nobody waits
            quiet = fd < 0 ? quiet + 1 : 0
            usleep(20_000)
            if fd >= 0 { close(fd) }
            usleep(20_000)
        }
        unlink(pipe)
    }

    /// When `createWorktree` fails because a checkout is in the way, that
    /// checkout isn't Crow's to touch.
    @Test func aCheckoutInTheWayIsNotTouched() async throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = try makeRepo(), main = root + "/main"
        try git(["clone", "-q", repo, main], in: root)
        try git(["config", "--unset", "core.trustctime"], in: repo)
        let second = try makeRacy(repo)
        await #expect(throws: (any Error).self) {
            try await GitManager().createWorktree(repoPath: main, worktreePath: repo, branch: "task")
        }
        try await Task.sleep(nanoseconds: 2_500_000_000)
        #expect(try modified(try indexPath(repo)).tv_sec == second)
        #expect(FreshGitIndex.settle(checkout: repo) == .settled, "there was nothing to touch")
    }

    @Test func noRepoIsLeft() throws {
        #expect(settle(root) == .left("it has no index"))
    }

    /// A cut index, or one with a byte too many, reads as none. One cut can't
    /// be told, where an extension ends: it still gives the right entries.
    @Test func aDamagedIndexNeverReadsWrong() throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let bytes = [UInt8](try #require(FileManager.default.contents(atPath: try indexPath(try makeRepo()))))
        func paths(_ bytes: [UInt8]) -> [String]? {
            FreshGitIndex.entries(of: bytes)?.map { String(decoding: $0.path, as: UTF8.self) }
        }
        #expect(paths(bytes) == ["a.txt", "b/c.txt"])
        let cuts = (0..<bytes.count).compactMap { paths(Array(bytes[..<$0])) }
        #expect(cuts.count <= 1)
        #expect(cuts.allSatisfy { $0 == ["a.txt", "b/c.txt"] })
        #expect(FreshGitIndex.entries(of: bytes + [0]) == nil)
    }

    /// With the real clock: `createWorktree` settles what it made.
    @Test func createWorktreeSettles() async throws {
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = try makeRepo(), origin = root + "/origin.git", made = root + "/made"
        try git(["clone", "-q", "--bare", repo, origin], in: root)
        try git(["clone", "-q", origin, root + "/main"], in: root)
        // The index gets the last moment of its last file's second, so the
        // outcome doesn't hang on when the checkout happened to run.
        let hook = root + "/main/.git/hooks/post-checkout"
        try Data("""
            #!/bin/sh
            touch -d "$(date -r b/c.txt +%Y-%m-%dT%H:%M:%S).999999999" "$(git rev-parse --git-path index)"

            """.utf8).write(to: URL(fileURLWithPath: hook))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        try await GitManager().createWorktree(
            repoPath: root + "/main", worktreePath: made, branch: "task")
        let file = try modified(made + "/b/c.txt").tv_sec
        for _ in 0..<200 where try modified(try indexPath(made)).tv_sec <= file {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(try modified(try indexPath(made)).tv_sec > file)
    }
}

private final class Counter: @unchecked Sendable {
    private(set) var count = 0
    func next() -> Int { count += 1; return count }
}
