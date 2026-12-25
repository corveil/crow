import CrowCore
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Each clone's `origin`, read with git off the main actor and kept until a
/// config file that defines it changes.
///
/// The PR-link passes ask for a session's repo on every board poll. They used
/// to run `git remote get-url origin` on the main actor, three times for each
/// session with no PR link, and everything else crowd does there (nearly every
/// RPC) waited for all of them.
///
/// A kept answer is reused while every file in its ``Stamp`` is unchanged.
/// That covers the clone's own config, `config.worktree` and the user's global
/// config (`get-url` expands `url.<base>.insteadOf` from there). It doesn't
/// cover a file pulled in by `include`/`includeIf`, an `onbranch:` condition
/// or the system config, so every answer is also read again after ``ttl``: a
/// change to one of those can go unnoticed for that long.
///
/// A failed read is never kept, so a clone that gains an `origin` is seen on
/// the next poll.
actor RepoOriginCache {
    /// What one clone's `origin` is, as of this poll.
    enum Origin: Sendable, Equatable {
        case known(PRLinkReconciler.RepoInfo)
        /// git answered with an error: no `origin`, no clone, or a git that
        /// had to be stopped.
        case none
        /// git (or the disk) hasn't answered yet. The read goes on, and a
        /// later poll picks up its answer.
        case unread
    }

    /// Runs `git remote get-url origin` in a folder. nil when it failed.
    typealias Git = @Sendable (_ repoPath: String) async -> String?

    private struct Entry {
        let stamp: Stamp
        let info: PRLinkReconciler.RepoInfo
        let readAt: ContinuousClock.Instant
    }

    /// The longest an answer is reused with no config file seen to change.
    static let defaultTTL: Duration = .seconds(600)
    /// The longest one ``origins(for:)`` call, and so a board poll, waits.
    static let defaultWait: Duration = .seconds(5)
    /// How long one git may run before it is stopped.
    static let gitLimit: Duration = .seconds(30)
    /// How many clones are read at a time.
    static let maxWorkers = 8

    private let ttl: Duration
    private let wait: Duration
    private let git: Git
    private let globalConfigs: [String]

    private var entries: [String: Entry] = [:]
    /// When each clone was last asked about.
    private var lastAsked: [String: ContinuousClock.Instant] = [:]
    /// Unread clones the log has named, so each is named once until it answers.
    private var reported: Set<String> = []
    /// This poll's answers so far.
    private(set) var answers: [String: Origin] = [:]
    private var pending: Set<String> = []
    /// Clones being read now. One that is stuck is never read twice at once.
    private var running: Set<String> = []
    private var workers: [Int: Task<Void, Never>] = [:]
    private var nextWorker = 0

    init(
        ttl: Duration = RepoOriginCache.defaultTTL,
        wait: Duration = RepoOriginCache.defaultWait,
        globalConfigs: [String] = RepoOriginCache.globalConfigPaths(env: ShellEnvironment.shared.env),
        git: @escaping Git = RepoOriginCache.liveGit()
    ) {
        self.ttl = ttl
        self.wait = wait
        self.globalConfigs = globalConfigs
        self.git = git
    }

    /// Clones with a kept answer. For tests.
    var keptPaths: Set<String> { Set(entries.keys) }

    /// The `origin` of each clone in `paths`, within ``wait``.
    ///
    /// A clone nothing has asked about for ``ttl`` is forgotten, so the cache
    /// doesn't grow without bound. Not at once when it is missing from `paths`:
    /// one poll asks twice, and the second time about fewer clones.
    func origins(for paths: Set<String>) async -> [String: Origin] {
        let now = ContinuousClock.now
        for path in paths { lastAsked[path] = now }
        lastAsked = lastAsked.filter { $0.value.duration(to: now) <= ttl }
        entries = entries.filter { lastAsked[$0.key] != nil }
        reported = reported.filter { lastAsked[$0] != nil }
        // A clone still being read again after its TTL keeps its known answer.
        answers = entries.filter { running.contains($0.key) }.mapValues { .known($0.info) }
        pending = paths.subtracting(running)
        // Only new workers are waited for. One still busy from an earlier call
        // has outlasted a wait already: its clone stays `unread` until it is
        // done, and costs no second wait.
        var started: [Task<Void, Never>] = []
        for _ in 0..<min(Self.maxWorkers - workers.count, pending.count) {
            let id = nextWorker
            nextWorker += 1
            let worker = Task { await self.work(id) }
            workers[id] = worker
            started.append(worker)
        }
        await Self.finish(started, within: wait)
        let result = Dictionary(uniqueKeysWithValues: paths.map { ($0, answers[$0] ?? .unread) })
        for (path, origin) in result {
            if origin != .unread {
                reported.remove(path)
            } else if reported.insert(path).inserted {
                CrowLog.info("[RepoOriginCache] git hasn't answered for \(path); its sessions get no PR link until it does")
            }
        }
        return result
    }

    private func work(_ id: Int) async {
        while let path = pending.popFirst() {
            running.insert(path)
            await check(path)
            running.remove(path)
        }
        workers[id] = nil
    }

    private func check(_ path: String) async {
        let globals = globalConfigs
        let stamp = await Self.offPool { Stamp(repoPath: path, globalConfigs: globals) }
        let kept = entries[path].flatMap { $0.stamp == stamp ? $0 : nil }
        if let kept {
            answers[path] = .known(kept.info)
            if kept.readAt.duration(to: .now) < ttl { return }
            // Past the TTL: read again, and leave the kept answer standing
            // while git is slow.
        } else {
            entries[path] = nil
        }
        let started = Date()
        guard let output = await git(path), let info = PRLinkReconciler.repoInfo(fromOrigin: output) else {
            entries[path] = nil
            answers[path] = Origin.none
            return
        }
        answers[path] = .known(info)
        // The stamp was taken before git ran, so an edit in between leaves a
        // stamp that no longer matches, and the next poll reads again.
        if let stamp, stamp.isSettled(at: started) {
            entries[path] = Entry(stamp: stamp, info: info, readAt: .now)
        } else {
            entries[path] = nil
        }
    }

    /// Wait for `tasks`, at most `limit`. They run on either way.
    private static func finish(_ tasks: [Task<Void, Never>], within limit: Duration) async {
        guard !tasks.isEmpty else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let timer = Task.detached {
                try? await Task.sleep(for: limit)
                done.resume()
            }
            Task.detached {
                for task in tasks { await task.value }
                timer.cancel()  // ends the sleep, which resumes `done` once
            }
        }
    }

    /// Run a blocking file read on a GCD thread: on a dead mount it can block
    /// for good, and must not hold a Swift concurrency thread or this actor.
    private static func offPool<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async { done.resume(returning: body()) }
        }
    }

    /// The real git, stopped after `limit`.
    static func liveGit(binary: String = "git", limit: Duration = RepoOriginCache.gitLimit) -> Git {
        { path in
            let run = Task {
                await StartWorkProcess.output(
                    [binary, "-C", path, "remote", "get-url", "origin"], cwd: nil, killOnCancel: true)
            }
            let killer = Task {
                try await Task.sleep(for: limit)
                run.cancel()
            }
            defer { killer.cancel() }
            return try? await run.value.get()
        }
    }

    /// The user-level config files git reads, whether or not they exist.
    static func globalConfigPaths(env: [String: String]) -> [String] {
        if let path = env["GIT_CONFIG_GLOBAL"] { return path.isEmpty ? [] : [path] }
        let home = env["HOME"] ?? NSHomeDirectory()
        let xdg = env["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.config"
        return [home + "/.gitconfig", xdg + "/git/config"]
    }
}

extension RepoOriginCache {
    /// The identity of every config file that can define a clone's `origin`.
    /// Two equal stamps mean none of them was edited, replaced, added or
    /// removed in between.
    struct Stamp: Sendable, Equatable {
        /// One file, symlinks followed (dotfile managers link `~/.gitconfig`).
        /// Not the modification time alone: two edits can share one tick, and a
        /// re-cloned repo is a new file. git replaces a config it edits, so
        /// the inode changes; the change time covers an edit in place.
        struct File: Sendable, Equatable {
            let path: String
            let device: UInt64
            let inode: UInt64
            let size: Int64
            let modified: [Int64]
            let changed: [Int64]

            /// nil when there is no such file.
            init?(_ path: String) {
                var info = stat()
                guard stat(path, &info) == 0 else { return nil }
                self.path = path
                device = UInt64(truncatingIfNeeded: info.st_dev)
                inode = UInt64(info.st_ino)
                size = Int64(info.st_size)
                #if canImport(Darwin)
                modified = [Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)]
                changed = [Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec)]
                #else
                modified = [Int64(info.st_mtim.tv_sec), Int64(info.st_mtim.tv_nsec)]
                changed = [Int64(info.st_ctim.tv_sec), Int64(info.st_ctim.tv_nsec)]
                #endif
            }
        }

        let files: [File]

        /// nil when `repoPath` has no `.git` of its own that can be followed
        /// to a config (a bare repo, a folder inside a clone, no clone): git
        /// may still find an `origin` there, but what defines it is unknown,
        /// so the answer isn't kept.
        init?(repoPath: String, globalConfigs: [String]) {
            guard let dirs = Self.gitDirs(repoPath: repoPath),
                  let config = File(dirs.common + "/config") else { return nil }
            files = [config] + ([dirs.gitDir + "/config.worktree"] + globalConfigs).compactMap(File.init)
        }

        /// Whether every file was last written well before `date`. One written
        /// within a coarse timestamp's tick (up to 2 s on some file systems)
        /// could be written again and look the same.
        func isSettled(at date: Date) -> Bool {
            let limit = Int64(date.timeIntervalSince1970) - 2
            return files.allSatisfy { $0.modified[0] < limit }
        }

        /// The checkout's own git folder, and the one that holds the shared
        /// config. They differ in a linked worktree, whose `.git` is a file
        /// naming the first, where `commondir` names the second.
        static func gitDirs(repoPath: String) -> (gitDir: String, common: String)? {
            let dotGit = repoPath + "/.git"
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory) else { return nil }
            if isDirectory.boolValue { return (dotGit, dotGit) }
            guard let line = firstLine(dotGit), line.hasPrefix("gitdir:") else { return nil }
            let gitDir = resolve(String(line.dropFirst("gitdir:".count)), from: repoPath)
            guard let common = firstLine(gitDir + "/commondir") else { return (gitDir, gitDir) }
            return (gitDir, resolve(common, from: gitDir))
        }

        private static func firstLine(_ path: String) -> String? {
            (try? String(contentsOfFile: path, encoding: .utf8))?
                .split(separator: "\n", maxSplits: 1).first.map(String.init)
        }

        private static func resolve(_ raw: String, from base: String) -> String {
            let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return path.hasPrefix("/") ? path : base + "/" + path
        }
    }
}
