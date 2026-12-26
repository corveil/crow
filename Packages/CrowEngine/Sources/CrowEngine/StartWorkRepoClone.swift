import CrowCore
import CrowProvider
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// What `start-work` does when no clone matches a GitHub ticket: find a clone
// whose `origin` has the repo's old name, else clone the repo. No LLM.

// MARK: - A repo's current name

/// Asks GitHub for repos' current names, all in one GraphQL query. A renamed
/// or transferred repo answers with its new name.
enum StartWorkRepoNames {
    /// The longest one lookup may take.
    static let limit: Duration = .seconds(30)
    /// How many repos one query asks for.
    static let batch = 100

    /// Whether `slug` is an `owner/repo` that can sit in the query's strings.
    static func isAskable(_ slug: String) -> Bool {
        let parts = slug.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return parts.count == 2 && parts.allSatisfy(StartWork.isSlugPart)
    }

    static func query(_ slugs: [String]) -> String {
        let fields = slugs.enumerated().map { index, slug -> String in
            let parts = slug.split(separator: "/")
            return "r\(index):repository(owner:\"\(parts[0])\",name:\"\(parts[1])\"){nameWithOwner}"
        }
        return "query{\(fields.joined(separator: " "))}"
    }

    /// Each slug's current name, lowercased. A slug GitHub answers
    /// `NOT_FOUND` for is left out: it isn't an old name of any repo this
    /// login can see. `gh` exits 1 then, with the other names still on
    /// stdout. Any other error, or a slug with neither a name nor an error,
    /// fails the whole lookup: nobody knows what that repo is.
    static func parse(_ run: StartWorkSetupRun, slugs: [String]) -> Result<[String: String], StartWorkIOError> {
        func failure(_ message: String) -> Result<[String: String], StartWorkIOError> {
            .failure(StartWorkIOError(StartWorkRepoCloner.safeError(message)))
        }
        guard let json = StartWork.jsonObject(run.stdout), let data = json["data"] as? [String: Any] else {
            return failure(run.stderr.isEmpty ? "gh exited \(run.exitCode) with an unreadable response" : run.stderr)
        }
        var missing: Set<String> = []
        for error in json["errors"] as? [[String: Any]] ?? [] {
            guard error["type"] as? String == "NOT_FOUND", let alias = (error["path"] as? [Any])?.first as? String else {
                return failure(error["message"] as? String ?? "GitHub answered with an error")
            }
            missing.insert(alias)
        }
        var names: [String: String] = [:]
        for (index, slug) in slugs.enumerated() {
            if let name = (data["r\(index)"] as? [String: Any])?["nameWithOwner"] as? String {
                names[slug] = name.lowercased()
            } else if !missing.contains("r\(index)") {
                return failure("GitHub didn't say what \(slug) is")
            }
        }
        return .success(names)
    }

    static func live(
        _ slugs: [String], gh: @escaping @Sendable (_ args: [String]) async -> StartWorkSetupRun
    ) async -> Result<[String: String], StartWorkIOError> {
        var names: [String: String] = [:]
        for start in stride(from: 0, to: slugs.count, by: batch) {
            let part = Array(slugs[start..<min(start + batch, slugs.count)])
            let run = await StartWorkTimeLimit.run(limit) { await gh(["api", "graphql", "-f", "query=\(query(part))"]) }
            guard let run else {
                return .failure(StartWorkIOError("GitHub didn't answer within \(limit.components.seconds)s"))
            }
            switch parse(run, slugs: part) {
            case .failure(let error): return .failure(error)
            case .success(let found): names.merge(found) { first, _ in first }
            }
        }
        return .success(names)
    }
}

// MARK: - The clone

/// Clones a repo into place whole or not at all.
///
/// The clone is made in `{workspace folder}/.crow-clones/{owner}/{repo}/{uuid}`:
/// on the same volume as its destination, so moving it there is one rename,
/// and under a hidden name, which no scan of a workspace folder reads. What an
/// interrupted clone left there is deleted before the next one of that repo,
/// so callers must hold the repo's ``StartWorkRepoLocks`` lock.
struct StartWorkRepoCloner: Sendable {
    static let temporaryFolder = ".crow-clones"
    /// The longest one clone may take.
    static let defaultLimit: Duration = .seconds(300)

    var limit = Self.defaultLimit
    /// `gh repo clone <slug> <path>`. Stopped when its task is cancelled.
    var run: @Sendable (_ slug: String, _ path: String) async -> StartWorkSetupRun

    static let live = StartWorkRepoCloner { slug, path in
        await StartWorkProcess.run(
            ["gh", "repo", "clone", slug, path],
            env: ["GIT_TERMINAL_PROMPT": "0", "GH_PROMPT_DISABLED": "1"], cwd: NSTemporaryDirectory(), killOnCancel: true)
    }

    /// Whether anything is at `path`, a dangling symlink too.
    static func isTaken(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    static func takenError(_ path: String) -> StartWorkIOError {
        StartWorkIOError("\(path) already exists and isn't a clone of it. Move or rename what is there")
    }

    /// Clone GitHub's `slug` to `{workspaceDir}/{name}`.
    func clone(_ slug: String, into workspaceDir: String, as name: String) async -> Result<Void, StartWorkIOError> {
        let fm = FileManager.default
        let destination = "\(workspaceDir)/\(name)"
        guard !Self.isTaken(destination) else { return .failure(Self.takenError(destination)) }
        let root = "\(workspaceDir)/\(Self.temporaryFolder)"
        let own = "\(root)/\(slug.lowercased())"
        let temporary = "\(own)/\(UUID().uuidString)"
        try? fm.removeItem(atPath: own)
        defer {
            try? fm.removeItem(atPath: own)
            // Only when empty: another repo's clone may be running beside it.
            rmdir((own as NSString).deletingLastPathComponent)
            rmdir(root)
        }
        do {
            try fm.createDirectory(atPath: own, withIntermediateDirectories: true)
        } catch {
            return .failure(StartWorkIOError("could not create \(own): \(error.localizedDescription)"))
        }
        let run = self.run
        guard let result = await StartWorkTimeLimit.run(limit, { await run(slug, temporary) }) else {
            return .failure(StartWorkIOError(
                "the clone didn't finish within \(limit.components.seconds)s, so it was stopped. "
                    + "If the repo is large, clone it to \(destination) yourself"))
        }
        guard result.exitCode == 0 else {
            return .failure(StartWorkIOError("gh repo clone exited \(result.exitCode): \(Self.safeError(result.stderr))"))
        }
        guard StartWorkCloneScan.origin(ofClone: temporary)?.slug == slug.lowercased() else {
            return .failure(StartWorkIOError("gh repo clone reported success, but its origin isn't \(slug)"))
        }
        do {
            try Self.moveIntoPlace(temporary, destination)
        } catch {
            return .failure(Self.isTaken(destination) ? Self.takenError(destination) : StartWorkIOError(
                "could not move the clone to \(destination): \(error.localizedDescription)"))
        }
        return .success(())
    }

    /// Rename, never onto something: a plain `rename` replaces an empty folder.
    private static func moveIntoPlace(_ from: String, _ to: String) throws {
        #if canImport(Darwin)
        if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        guard code == ENOTSUP || code == EINVAL else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        #endif
        // Checks for the destination itself, just before it renames.
        try FileManager.default.moveItem(atPath: from, toPath: to)
    }

    /// The end of a command's stderr, with credentials removed first, so the
    /// cut can't leave part of one that no longer looks like one.
    static func safeError(_ stderr: String) -> String {
        let noUserInfo = stderr.replacingOccurrences(
            of: "([A-Za-z][A-Za-z0-9+.-]*://)[^/\\s]*@", with: "$1", options: .regularExpression)
        return String(ProviderError.redactSecrets(noUserInfo).trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))
    }
}

// MARK: - One at a time per repo

/// A place among the starts that may run at once, which a start gives up
/// while it only waits for another. ``DeterministicDispatcher`` sets it.
struct StartWorkSlot: Sendable {
    @TaskLocal static var current: StartWorkSlot?

    var release: @Sendable () async -> Void
    var acquire: @Sendable () async -> Void
}

/// One lock per repo, held while `start-work` looks for its clone on GitHub
/// and makes one. The second start waits, then finds the first one's clone.
public actor StartWorkRepoLocks {
    public static let shared = StartWorkRepoLocks()

    private var held: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    public init() {}

    nonisolated func withLock<T: Sendable>(
        _ repo: String, _ body: @Sendable () async throws -> T
    ) async throws -> T {
        if await !tryAcquire(repo) {
            // Several starts waiting here must not take every dispatch slot
            // from other repos. No deadlock: nobody waits for a lock while
            // holding a slot.
            let slot = StartWorkSlot.current
            await slot?.release()
            await acquire(repo)
            await slot?.acquire()
        }
        do {
            let result = try await body()
            await release(repo)
            return result
        } catch {
            await release(repo)
            throw error
        }
    }

    /// How many wait for `repo`'s lock. For tests.
    func waiters(_ repo: String) -> Int { waiting[repo]?.count ?? 0 }

    private func tryAcquire(_ repo: String) -> Bool { held.insert(repo).inserted }

    private func acquire(_ repo: String) async {
        if tryAcquire(repo) { return }
        // `release` hands the lock straight to the first one waiting.
        await withCheckedContinuation { waiting[repo, default: []].append($0) }
    }

    private func release(_ repo: String) {
        guard var queue = waiting[repo], !queue.isEmpty else {
            held.remove(repo)
            return
        }
        let next = queue.removeFirst()
        waiting[repo] = queue.isEmpty ? nil : queue
        next.resume()
    }
}

// MARK: - A time limit

enum StartWorkTimeLimit {
    /// `work`'s result, or nil once `limit` passes. Its task is then cancelled
    /// and given `grace` to stop; one that doesn't is no longer waited for.
    static func run<T: Sendable>(
        _ limit: Duration, grace: Duration = .seconds(5), _ work: @escaping @Sendable () async -> T
    ) async -> T? {
        let state = State<T>()
        return await withCheckedContinuation { continuation in
            state.begin(continuation)
            let task = Task { state.finish(await work()) }
            state.setTimer(Task {
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled, state.expire() else { return }
                task.cancel()
                try? await Task.sleep(for: grace)
                state.finish(nil)
            })
        }
    }

    private final class State<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?
        private var timer: Task<Void, Never>?
        private var expired = false
        private var finished = false

        func begin(_ continuation: CheckedContinuation<T?, Never>) {
            lock.lock(); defer { lock.unlock() }
            self.continuation = continuation
        }

        func setTimer(_ timer: Task<Void, Never>) {
            lock.lock(); defer { lock.unlock() }
            if finished { timer.cancel() } else { self.timer = timer }
        }

        /// False when the work was already done.
        func expire() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !finished else { return false }
            expired = true
            return true
        }

        /// The first call wins. Past the limit any result reads as nil.
        func finish(_ result: T?) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let waiting = continuation
            continuation = nil
            let answer = expired ? nil : result
            timer?.cancel()
            lock.unlock()
            waiting?.resume(returning: answer)
        }
    }
}
