import CrowCore
import Foundation

/// Spares the first `git status` in a new checkout from reading every file.
///
/// Git compares whole seconds. A file last written in the second its index was
/// written in might have changed after the index recorded it, so git reads the
/// file to be sure ("racily clean"). After a fast `git worktree add` that is
/// most of the tree, and where a security scanner answers each first open,
/// reading it takes seconds. Claude Code runs `git status` before its first
/// request and waits for it.
///
/// Crow asks the file system the same question without opening a file. Once
/// that second is over, it compares each such file's times with the ones git
/// recorded, which both hold to the nanosecond. When every file is as git left
/// it, the index's own time moves to the next second, and git stops asking. A
/// later edit gets a later second, so git sees it by the file's time. Another
/// file put in its place has another inode, which git compares too. When
/// anything differs, is missing or can't be told, the index stays as it is, and
/// git reads the files as before. The index's contents never change.
///
/// Only on a disk of this machine. A network drive answers from a cache, so the
/// times of a file another machine has just edited can be the old ones.
///
/// To make git read every file again, give the index an old time:
/// `touch -t 200001010000 "$(git rev-parse --git-path index)"`.
public enum FreshGitIndex {
    enum Outcome: Equatable {
        case settled
        /// No file shares the index's second: git reads none of them anyway.
        case nothingToDo
        /// Git has to read the files itself, and why.
        case left(String)
    }

    /// Settle `checkout`'s index in the background. It takes up to about a
    /// second, nearly all of it waiting, and nobody has to wait for it: an
    /// agent that runs `git status` sooner gets what it gets today. Safe for
    /// any path and at any time.
    public static func settleSoon(checkout: String) {
        // It waits, runs git and looks at files, so not on Swift's shared threads.
        DispatchQueue.global(qos: .userInitiated).async {
            switch settle(checkout: checkout) {
            case .settled: CrowLog.info("[FreshGitIndex] \(checkout): settled")
            case .nothingToDo: break
            case .left(let why): CrowLog.info("[FreshGitIndex] \(checkout): left as it is, \(why)")
            }
        }
    }

    /// `now` is the time the checkout's file system would stamp on a write.
    @discardableResult
    static func settle(
        checkout: String, now: (String) -> timespec? = fileSystemTime,
        gitComparesAll: (String) -> Bool = { gitComparesAll(checkout: $0) },
        isOnLocalDisk: (String) -> Bool = isOnLocalDisk
    ) -> Outcome {
        guard let index = indexPath(checkout: checkout), let first = Times(path: index) else {
            return .left("it has no index")
        }
        guard isOnLocalDisk(checkout) else { return .left("it isn't on a disk Crow knows to be this machine's") }
        guard gitComparesAll(checkout) else { return .left("git is set to compare less of each file, or can't say") }
        // Wait until the index's second is over: only then does every later
        // write get a later one.
        let dotGit = (checkout as NSString).appendingPathComponent(".git")
        var clock = now(dotGit)
        for _ in 0..<3 {
            guard let time = clock, time.tv_sec <= first.modified.tv_sec else { break }
            Thread.sleep(forTimeInterval: 1.005 - Double(time.tv_nsec) / 1e9)
            clock = now(dotGit)
        }

        // From here on, one open file: git replaces an index and never writes
        // into it, so if another git is faster, this changes the time of a file
        // nobody reads anymore.
        let fd = open(index, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return .left("its index can't be opened") }
        defer { close(fd) }
        guard let written = Times(descriptor: fd) else { return .left("its index isn't a file") }
        guard let clock, clock.tv_sec > written.modified.tv_sec else { return .left("its index is too new") }
        guard let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd(),
              let entries = Self.entries(of: [UInt8](data)) else {
            return .left("its index has a form Crow doesn't read")
        }

        let second = UInt32(truncatingIfNeeded: written.modified.tv_sec)
        let racy = entries.filter { $0.modified.seconds >= second && $0.mode & 0o170000 != 0o160000 }
        guard !racy.isEmpty else { return .nothingToDo }
        let indexTime = Stamp(written.modified)
        for entry in racy {
            // A write after the index has the index's time or a later one, so
            // it can't pass for the file git recorded. Where times are whole
            // seconds, this is where Crow gives up.
            guard entry.modified < indexTime, entry.changed < indexTime else {
                return .left("the times of a file and the index are too close to tell")
            }
            var st = stat()
            let path = Array(checkout.utf8) + [UInt8(ascii: "/")] + entry.path + [0]
            guard path.withUnsafeBytes({ lstat($0.bindMemory(to: CChar.self).baseAddress!, &st) }) == 0 else {
                // Git sees a missing file without reading it. But its folder may
                // only be moved away, with an edit made in this second, and a
                // move back changes neither the file's times nor its inode.
                return .left("a file is missing or can't be looked at")
            }
            let times = Times(st)
            guard Stamp(times.modified) == entry.modified, Stamp(times.changed) == entry.changed,
                  UInt32(truncatingIfNeeded: st.st_ino) == entry.inode,
                  UInt32(truncatingIfNeeded: st.st_size) == entry.size else {
                return .left("a file changed after git wrote it")
            }
        }
        let later = timespec(tv_sec: written.modified.tv_sec + 1, tv_nsec: 0)
        return futimens(fd, [later, later]) == 0 ? .settled : .left("its index's time can't be set")
    }

    /// `.git/index`, or the index in the folder a linked worktree's `.git` file names.
    static func indexPath(checkout: String) -> String? {
        let dotGit = (checkout as NSString).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDir) else { return nil }
        if isDir.boolValue { return dotGit + "/index" }
        guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8), text.hasPrefix("gitdir:") else { return nil }
        let dir = text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        return (dir.hasPrefix("/") ? dir : (checkout as NSString).appendingPathComponent(dir)) + "/index"
    }

    /// The file system's own clock, read by touching `.git`, whose time git
    /// doesn't use. It can trail the system's clock: by some milliseconds on
    /// Linux.
    static func fileSystemTime(dotGit: String) -> timespec? {
        guard utimensat(AT_FDCWD, dotGit, nil, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        var st = stat()
        return lstat(dotGit, &st) == 0 ? Times(st).modified : nil
    }

    /// Whether git compares change times and inodes, as it does unless told
    /// otherwise. Without them, a file written in the index's second and put in
    /// place later, with its time kept, looks like the one git recorded. Either
    /// setting counts whatever its value: almost nobody sets one to the default.
    /// A git that says nothing for `limit` seconds is stopped; it only reads.
    static func gitComparesAll(checkout: String, limit: TimeInterval = 10) -> Bool {
        guard let output = try? GitProcess.run(
            ["git", "-C", checkout, "config", "--list", "--name-only", "-z"],
            environment: ShellEnvironment.shared.env, silenceLimit: limit),
            output.end == .exited(0) else { return false }
        return !String(decoding: output.stdout, as: UTF8.self).split(separator: "\0")
            .contains { ["core.trustctime", "core.checkstat"].contains($0) }
    }

    /// Whether `path` is on a file system this machine keeps itself, so `lstat`
    /// says what is so now. One that isn't named here counts as a network drive.
    static func isOnLocalDisk(_ path: String) -> Bool {
        #if canImport(Darwin)
        var info = statfs()
        guard statfs(path, &info) == 0 else { return false }
        return withUnsafeBytes(of: info.f_fstypename) { $0.prefix { $0 != 0 }.elementsEqual("apfs".utf8) }
        #else
        // Swift's Glibc has no `statfs`. coreutils calls ext4 `ext2/ext3`.
        guard let output = try? GitProcess.run(
            ["stat", "-f", "-c", "%T", path], environment: ShellEnvironment.shared.env, silenceLimit: 10),
            output.end == .exited(0) else { return false }
        return ["ext2/ext3", "xfs", "btrfs", "f2fs", "zfs", "tmpfs", "overlayfs"]
            .contains(String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .newlines))
        #endif
    }

    // MARK: - Times

    private struct Times {
        let modified: timespec
        let changed: timespec

        init(_ st: stat) {
            #if canImport(Darwin)
            (modified, changed) = (st.st_mtimespec, st.st_ctimespec)
            #else
            (modified, changed) = (st.st_mtim, st.st_ctim)
            #endif
        }

        init?(path: String) {
            var st = stat()
            guard lstat(path, &st) == 0 else { return nil }
            self.init(st)
        }

        init?(descriptor: Int32) {
            var st = stat()
            guard fstat(descriptor, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
            self.init(st)
        }
    }

    /// A time as the index holds it.
    struct Stamp: Equatable, Comparable {
        let seconds: UInt32
        let nanoseconds: UInt32

        init(seconds: UInt32, nanoseconds: UInt32) {
            (self.seconds, self.nanoseconds) = (seconds, nanoseconds)
        }

        init(_ time: timespec) {
            self.init(
                seconds: UInt32(truncatingIfNeeded: time.tv_sec), nanoseconds: UInt32(truncatingIfNeeded: time.tv_nsec))
        }

        static func < (a: Stamp, b: Stamp) -> Bool { (a.seconds, a.nanoseconds) < (b.seconds, b.nanoseconds) }
    }

    // MARK: - The index (`man gitformat-index`)

    struct Entry {
        let changed: Stamp
        let modified: Stamp
        let inode: UInt32
        let mode: UInt32
        let size: UInt32
        let path: [UInt8]
    }

    /// What an index may hold besides its entries. Any other extension makes
    /// Crow leave the index alone: a split index (`link`) keeps entries in
    /// another file, and the untracked cache (`UNTR`) and fsmonitor (`FSMN`)
    /// judge more than these entries, the first by the index's own time.
    private static let knownExtensions: Set<[UInt8]> =
        Set(["TREE", "REUC", "EOIE", "IEOT", "sdir"].map { Array($0.utf8) })

    /// The entries of an index, or `nil` unless all of it reads as one. The
    /// file doesn't say how long its hashes are; only the right length does.
    static func entries(of bytes: [UInt8]) -> [Entry]? {
        entries(of: bytes, hashLength: 20) ?? entries(of: bytes, hashLength: 32)
    }

    private static func entries(of bytes: [UInt8], hashLength: Int) -> [Entry]? {
        func number(_ at: Int) -> UInt32 { bytes[at..<at + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        func stamp(_ at: Int) -> Stamp { Stamp(seconds: number(at), nanoseconds: number(at + 4)) }
        let end = bytes.count - hashLength
        guard end >= 12, bytes.starts(with: Array("DIRC".utf8)) else { return nil }
        let version = number(4)
        guard (2...4).contains(version) else { return nil }

        var entries: [Entry] = []
        var path: [UInt8] = []
        var at = 12
        for _ in 0..<number(8) {
            let start = at
            at += 40 + hashLength + 2
            guard at + 2 < end else { return nil }
            let flags = UInt32(bytes[at - 2]) << 8 | UInt32(bytes[at - 1])
            if flags & 0x4000 != 0 {
                guard version > 2 else { return nil }
                at += 2
            }
            if version == 4 {
                // The path drops this many bytes of the one before it.
                var byte = bytes[at]
                var drop = Int(byte & 127)
                at += 1
                while byte & 128 != 0 {
                    guard at < end, drop <= path.count else { return nil }
                    byte = bytes[at]
                    drop = (drop + 1) << 7 + Int(byte & 127)
                    at += 1
                }
                guard drop <= path.count else { return nil }
                path.removeLast(drop)
            } else {
                path.removeAll()
            }
            guard at < end, let null = bytes[at..<end].firstIndex(of: 0) else { return nil }
            path += bytes[at..<null]
            guard !path.isEmpty, Int(flags & 0xFFF) == min(path.count, 0xFFF) else { return nil }
            at = version == 4 ? null + 1 : start + (null - start + 8) & ~7
            entries.append(Entry(
                changed: stamp(start), modified: stamp(start + 8), inode: number(start + 20),
                mode: number(start + 24), size: number(start + 36), path: path))
        }
        while at < end {
            guard at + 8 <= end, knownExtensions.contains(Array(bytes[at..<at + 4])) else { return nil }
            at += 8 + Int(number(at + 4))
        }
        return at == end ? entries : nil
    }
}
