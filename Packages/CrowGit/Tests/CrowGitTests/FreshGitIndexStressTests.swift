import Foundation
import Testing
@testable import CrowGit

/// Tries to make ``FreshGitIndex`` hide an edit: real checkouts and the real
/// clock, with random changes to the files, and git itself, running before,
/// during and after `settle`. Every edit keeps the file's size, because that is
/// the kind git can miss.
///
/// The truth is git's own: the same index, dated so early that git reads every
/// file. What that shows and the real index doesn't is a hidden edit.
///
/// A longer run: `CROW_INDEX_STRESS=2000`, and `CROW_INDEX_STRESS_SEED` for
/// other changes. The timing differs from run to run, so a seed gives the same
/// changes, not always the same result.
@Suite("FreshGitIndex under random changes")
struct FreshGitIndexStressTests {
    @Test func noChangeIsEverHidden() async throws {
        let env = ProcessInfo.processInfo.environment
        let count = env["CROW_INDEX_STRESS"].flatMap(Int.init) ?? 60
        let seed = env["CROW_INDEX_STRESS_SEED"].flatMap(UInt64.init) ?? 0
        let root = NSTemporaryDirectory() + "index-stress-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try StressCheckout.makeOrigin(root)

        let results = Results()
        // The cases block, so not on Swift's shared threads.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 10
        await withCheckedContinuation { done in
            for n in 0..<count {
                queue.addOperation {
                    var checkout = StressCheckout(root: root, number: n, seed: seed)
                    results.add(Result { try checkout.run() }, "case \(n), seed \(seed), \(checkout.form)")
                    try? FileManager.default.removeItem(atPath: checkout.path)
                }
            }
            queue.addBarrierBlock { done.resume() }
        }

        for failure in results.failures { Issue.record("\(failure)") }
        // The run has to have met both sides, or it shows nothing.
        #expect(results.settled > 0, "no index settled")
        #expect(results.carelessHides > 0, "no case where moving the index's time without looking hides an edit")
        if count > 60 {
            print("\(count) cases: \(results.settled) settled, \(results.carelessHides) where looking mattered,",
                  "outcomes \(results.outcomes)")
        }
    }
}

private final class Results: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var failures: [String] = []
    private(set) var settled = 0, carelessHides = 0
    private(set) var outcomes: [String: Int] = [:]

    func add(_ result: Result<StressCheckout.Verdict, Error>, _ name: String) {
        lock.lock()
        defer { lock.unlock() }
        switch result {
        case .failure(let error): failures.append("\(name): \(error)")
        case .success(let verdict):
            outcomes["\(verdict.outcome)", default: 0] += 1
            if verdict.outcome == .settled { settled += 1 }
            if verdict.carelessHides { carelessHides += 1 }
            guard !verdict.hidden.isEmpty else { return }
            failures.append("\(name) hid \(verdict.hidden) after \(verdict.log)")
        }
    }
}

/// One checkout, what is done to it, and what git then says.
private struct StressCheckout {
    enum Form: CaseIterable { case plain, linkedWorktree, version4, sparse, sparseIndex, splitIndex, submodule }

    struct Verdict {
        var outcome: FreshGitIndex.Outcome
        var hidden: [String]
        /// Moving the index's time without looking would have hidden an edit.
        var carelessHides: Bool
        var log: [String]
    }

    struct Failed: Error { let what: String }

    static let files = ["a", "b", "one/c", "one/d", "one/deep/e", "two/c", "two/d", "two/f"]
    static let folders = ["one", "two", "one/deep"]

    let root: String
    let form: Form
    private(set) var path: String
    private var random: SplitMix64
    private var contents = 0
    private var log: [String] = []
    private var putBack: [() -> Void] = []

    init(root: String, number: Int, seed: UInt64) {
        self.root = root
        form = Form.allCases[number % Form.allCases.count]
        path = "\(root)/case-\(number)"
        random = SplitMix64(state: seed << 32 | UInt64(number))
    }

    // MARK: - Git

    @discardableResult
    static func git(_ args: [String], in dir: String, index: String? = nil, mayFail: Bool = false) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git", "-C", dir, "-c", "protocol.file.allow=always", "-c", "gc.auto=0"] + args
        var env = ProcessInfo.processInfo.environment
        for who in ["AUTHOR", "COMMITTER"] {
            env["GIT_\(who)_NAME"] = "Test"; env["GIT_\(who)_EMAIL"] = "test@example.com"
        }
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"; env["GIT_CONFIG_SYSTEM"] = "/dev/null"
        env["GIT_INDEX_FILE"] = index
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard mayFail || p.terminationStatus == 0 else { throw Failed(what: "git \(args)") }
        return String(decoding: data, as: UTF8.self)
    }

    static func makeOrigin(_ root: String) throws {
        for (repo, files) in [("sub", ["s"]), ("origin", files)] {
            let dir = "\(root)/\(repo)"
            for file in files {
                let url = URL(fileURLWithPath: "\(dir)/\(file)")
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("000\n".utf8).write(to: url)
            }
            try git(["init", "-q", "-b", "main"], in: dir)
            if repo == "origin" {
                try FileManager.default.createSymbolicLink(atPath: dir + "/link", withDestinationPath: "a")
                try git(["submodule", "--quiet", "add", root + "/sub", "sub"], in: dir)
            }
            try git(["add", "."], in: dir)
            try git(["commit", "-qm", "one"], in: dir)
        }
    }

    private func git(_ args: String...) throws { try Self.git(args, in: path) }

    /// A checkout of this form whose files and index git has just written.
    private mutating func make() throws {
        try Self.git(["clone", "-q", root + "/origin", path], in: root)
        switch form {
        case .plain: break
        case .linkedWorktree:
            try git("worktree", "add", "-q", "linked")
            path += "/linked"
        case .version4: try git("update-index", "--index-version", "4")
        case .sparse: try git("sparse-checkout", "set", "--cone", "one")
        case .sparseIndex: try git("sparse-checkout", "set", "--cone", "--sparse-index", "one")
        case .splitIndex: try git("update-index", "--split-index")
        case .submodule: try git("submodule", "--quiet", "update", "--init")
        }
        // Git writes them again, early in a second: then the index shares it.
        for file in Self.files { unlink(path + "/" + file) }
        while Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1) > 0.5 { usleep(20_000) }
        try git("checkout", "-q", "--", ".")
        // A real checkout takes longer than these few files. Linux stamps them
        // all with one tick of its clock, and Crow leaves such an index alone.
        usleep(10_000)
        if let index = FreshGitIndex.indexPath(checkout: path) { try setModified(index, nil) }
    }

    // MARK: - The run

    mutating func run() throws -> Verdict {
        try make()
        let checkout = path
        let settling = Settling()
        let early = Int.random(in: 0...3, using: &random) == 0
        if early { settling.start(checkout) }
        for n in 0..<Int.random(in: 0...5, using: &random) {
            if !early, n == 1 { settling.start(checkout) }
            pause(upTo: 350)
            try change()
        }
        let outcome = settling.wait(checkout)
        for _ in 0..<Int.random(in: 0...2, using: &random) { try change() }
        while let back = putBack.popLast() { back() }
        return try verdict(outcome)
    }

    private func verdict(_ outcome: FreshGitIndex.Outcome) throws -> Verdict {
        guard let index = FreshGitIndex.indexPath(checkout: path) else { throw Failed(what: "no index") }
        let shown = try status(index: index)
        let truth = try status(index: index, dated: 1)
        let careless = try status(index: index, dated: Int(Date().timeIntervalSince1970) + 10)
        return Verdict(
            outcome: outcome, hidden: truth.subtracting(shown).sorted(),
            carelessHides: !truth.subtracting(careless).isEmpty, log: log)
    }

    /// What `git status` says with this index, or with a copy that has another time.
    private func status(index: String, dated second: Int? = nil) throws -> Set<String> {
        var used = index
        if let second {
            used = index + "-copy"
            try? FileManager.default.removeItem(atPath: used)
            try FileManager.default.copyItem(atPath: index, toPath: used)
            try setModified(used, timespec(tv_sec: second, tv_nsec: 0))
        }
        let out = try Self.git(["--no-optional-locks", "status", "--porcelain"], in: path, index: used)
        return Set(out.split(separator: "\n").map(String.init))
    }

    // MARK: - Changes

    private enum Change: CaseIterable {
        case edit, editKeepingTime, replace, replaceKeepingTime, swapFiles, swapFolders
        case fileAway, folderAway, putBack, remove, touch, touchBack, chmod, hardLink
        case editSubmodule, gitAdd, gitStatus, gitReset, gitStash, gitSplit, gitSparse
    }

    /// These write an index, and first put back what is away. An index git
    /// writes while an edited file is away hides the edit once the file is back,
    /// without any help: `git add` of another file is enough.
    private static let byGit: Set<Change> = [.gitAdd, .gitStatus, .gitReset, .gitStash, .gitSplit, .gitSparse]

    private mutating func change() throws {
        let change = Change.allCases.randomElement(using: &random)!
        let present = Self.files.map { path + "/" + $0 }.filter { access($0, F_OK) == 0 }
        guard present.count > 1 else { return }
        let file = present.randomElement(using: &random)!
        let other = present.randomElement(using: &random)!
        let folder = path + "/" + Self.folders.randomElement(using: &random)!
        let spare = "\(root)/spare-\(UUID().uuidString)"
        log.append("\(change) \(file.dropFirst(path.count + 1))")
        let before = try stat(file)
        if Self.byGit.contains(change) { while let back = putBack.popLast() { back() } }

        switch change {
        case .edit: try edit(file)
        case .editKeepingTime:
            try edit(file)
            try setModified(file, before.modified)
        case .replace, .replaceKeepingTime:
            // As an editor saves: a new file, renamed into place.
            try next().write(to: URL(fileURLWithPath: spare))
            if change == .replaceKeepingTime { try setModified(spare, before.modified) }
            pause(upTo: 100)
            rename(spare, file)
        case .swapFiles: swap(file, other, by: spare)
        case .swapFolders: swap(path + "/one", path + "/two", by: spare)
        case .fileAway, .folderAway:
            let from = change == .fileAway ? file : folder
            guard rename(from, spare) == 0 else { return }
            let inside = change == .fileAway ? spare
                : FileManager.default.enumerator(atPath: spare)?.compactMap { $0 as? String }
                    .map { spare + "/" + $0 }.first { (try? stat($0))?.isFile == true }
            if let inside, Bool.random(using: &random) { try edit(inside) }
            putBack.append { rename(spare, from) }
        case .putBack: putBack.popLast()?()
        case .remove: unlink(file)
        case .touch: try setModified(file, nil)
        case .touchBack:
            try edit(file)
            try setModified(file, timespec(tv_sec: before.modified.tv_sec, tv_nsec: 999_999_999))
        case .chmod: Foundation.chmod(file, before.executable ? 0o644 : 0o755)
        case .hardLink:
            link(file, spare)
            try edit(spare)
        case .editSubmodule: if access(path + "/sub/s", F_OK) == 0 { try edit(path + "/sub/s") }
        // Git may fail here: a file is removed, or there is nothing to stash.
        case .gitAdd: try Self.git(["add", file], in: path, mayFail: true)
        case .gitStatus: try Self.git(["status"], in: path, mayFail: true)
        case .gitReset: try Self.git(["reset", "-q", "--hard"], in: path, mayFail: true)
        case .gitStash: try Self.git(["stash", "-q"], in: path, mayFail: true)
        case .gitSplit: try Self.git(["update-index", "--split-index"], in: path, mayFail: true)
        case .gitSparse: try Self.git(["sparse-checkout", "set", "--cone", "two"], in: path, mayFail: true)
        }
    }

    /// Content no file had before, always the same size.
    private mutating func next() -> Data {
        contents += 1
        return Data((String(1000 + contents).dropFirst() + "\n").utf8)
    }

    /// In place, as a script would.
    private mutating func edit(_ file: String) throws {
        guard let handle = FileHandle(forWritingAtPath: file) else { return }
        try handle.write(contentsOf: next())
        try handle.close()
    }

    private func swap(_ a: String, _ b: String, by spare: String) {
        guard a != b, rename(a, spare) == 0 else { return }
        rename(b, a)
        rename(spare, b)
    }

    private mutating func pause(upTo milliseconds: UInt32) {
        usleep(UInt32.random(in: 0...milliseconds, using: &random) * 1000)
    }

    private func setModified(_ file: String, _ time: timespec?) throws {
        let done = time.map { utimensat(AT_FDCWD, file, [$0, $0], 0) } ?? utimensat(AT_FDCWD, file, nil, 0)
        guard done == 0 else { throw Failed(what: "can't set the time of \(file)") }
    }

    private func stat(_ file: String) throws -> (modified: timespec, isFile: Bool, executable: Bool) {
        var st = Foundation.stat()
        guard lstat(file, &st) == 0 else { throw Failed(what: "no \(file)") }
        #if canImport(Darwin)
        let modified = st.st_mtimespec
        #else
        let modified = st.st_mtim
        #endif
        return (modified, st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o100 != 0)
    }
}

/// `settle` running beside the changes.
private final class Settling: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var outcome: FreshGitIndex.Outcome?
    private var started = false

    func start(_ checkout: String) {
        started = true
        DispatchQueue.global().async {
            self.outcome = FreshGitIndex.settle(checkout: checkout)
            self.done.signal()
        }
    }

    func wait(_ checkout: String) -> FreshGitIndex.Outcome {
        if !started { start(checkout) }
        done.wait()
        return outcome!
    }
}

private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
