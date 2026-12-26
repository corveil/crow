import Foundation

/// `spawn-child`'s `git fetch` runs one at a time in each clone, each for a
/// bounded time (crow#1834).
///
/// Every spawn fetches origin in the workspace's shared clone before it picks
/// a branch, and two fetches that overlap in one clone fail when origin has
/// moved since the last one: both update `refs/remotes/origin/main`, and the
/// second finds it changed under it (`cannot lock ref …: is at … but expected
/// …`). A spawn with no parent takes no RPC lane, and the web sidebar's
/// new-session draft sends them back to back (⌘/Ctrl+Enter), so the runner
/// queues its fetches here, per clone, in the order they come.
///
/// A queue must not hang on one fetch: a fetch stuck on a dead connection
/// (after a laptop sleeps, say) would hold every later spawn in that clone,
/// children from `crow spawn-child`, MCP and dispatch too. So each git run
/// here has a time limit. Past it, its task is cancelled (the live git is
/// killed: ``ChildSpawnIO/live()``), its spawn is refused saying so, and the
/// next fetch goes ahead.
///
/// A fetch that still meets a ref lock (a `git fetch` crowd didn't start, in
/// a terminal or an editor) is tried once more after a short wait. Any other
/// failure is returned as it is.
public actor ChildSpawnFetchGate {
    public static let shared = ChildSpawnFetchGate()

    /// The last fetch queued in each clone, by its path.
    private var tails: [String: Task<Void, Never>] = [:]
    private let retryDelayNanoseconds: UInt64
    private let limitNanoseconds: UInt64

    /// `limitNanoseconds`: the longest one git run may take. 90 s leaves a
    /// spawn time to make its worktree and start its agent within the web
    /// draft's 180 s wait.
    public init(retryDelayNanoseconds: UInt64 = 500_000_000, limitNanoseconds: UInt64 = 90_000_000_000) {
        self.retryDelayNanoseconds = retryDelayNanoseconds
        self.limitNanoseconds = limitNanoseconds
    }

    /// `git <args>` in `clone`, once every fetch queued there before it is done.
    public func fetch(
        _ args: [String], in clone: String, git: @escaping WorktreeSessionSettings.Git
    ) async -> Result<String, StartWorkIOError> {
        let previous = tails[clone]
        let delay = retryDelayNanoseconds
        let limit = limitNanoseconds
        let mine = Task<Result<String, StartWorkIOError>, Never> {
            await previous?.value
            let first = await Self.bounded(limit, args, in: clone) { await git(args, clone) }
            guard case .failure(let error) = first, Self.isRefLockContention(error) else { return first }
            try? await Task.sleep(nanoseconds: delay)
            return await Self.bounded(limit, args, in: clone) { await git(args, clone) }
        }
        let tail = Task<Void, Never> { _ = await mine.value }
        tails[clone] = tail
        let result = await mine.value
        if tails[clone] == tail { tails[clone] = nil }
        return result
    }

    /// `run`'s fetch, in the same queue, for a caller that waits for it however
    /// long it takes: `start-work`, whose fetch has never had a limit (a clone
    /// far behind origin can need minutes, and a stopped fetch keeps nothing).
    /// Past the limit the queue goes on without it, and it isn't stopped.
    public func queued<T: Sendable>(in clone: String, _ run: @escaping @Sendable () async -> T) async -> T {
        let previous = tails[clone]
        let limit = limitNanoseconds
        let mine = Task<T, Never> {
            await previous?.value
            return await run()
        }
        let tail = Task<Void, Never> {
            await previous?.value
            _ = await Self.bounded(limit, [], in: clone) {
                _ = await mine.value
                return .success("")
            }
        }
        tails[clone] = tail
        let result = await mine.value
        if tails[clone] == tail { tails[clone] = nil }
        return result
    }

    /// `run`'s result, or a failure once `limit` passes, whichever comes
    /// first. Past the limit `run`'s task is cancelled and no longer waited
    /// for, so a run that ignores cancellation can't hold the queue either.
    /// A killed fetch keeps nothing it had downloaded, so a healthy fetch too
    /// big for the limit (a clone far behind origin) would meet it on every
    /// try: the refusal says how to get past it.
    static func bounded(
        _ limit: UInt64, _ args: [String], in clone: String,
        _ run: @escaping @Sendable () async -> Result<String, StartWorkIOError>
    ) async -> Result<String, StartWorkIOError> {
        let once = Once()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Result<String, StartWorkIOError>, Never>) in
            let work = Task {
                let result = await run()
                once.resume(continuation, with: result)
                once.timer?.cancel()
            }
            once.timer = Task {
                try? await Task.sleep(nanoseconds: limit)
                guard !Task.isCancelled else { return }
                let seconds = max(1, Int((Double(limit) / 1_000_000_000).rounded(.up)))
                let command = "git " + args.joined(separator: " ")
                let gaveUp = once.resume(continuation, with: .failure(StartWorkIOError(
                    "\(command) didn't finish within \(seconds)s, so it was stopped. Check that origin is "
                        + "reachable. If it is and the clone is far behind origin, run `\(command)` in \(clone) "
                        + "yourself, then try again.")))
                if gaveUp { work.cancel() }
            }
        }
    }

    /// True when git failed because another git held or moved a ref under it:
    /// worth one more try, unlike a network or auth failure. The error keeps
    /// only the end of git's stderr, which can cut off `cannot lock ref`, so
    /// the line fetch prints for the ref it couldn't update counts too.
    public nonisolated static func isRefLockContention(_ error: StartWorkIOError) -> Bool {
        let text = error.description
        return text.contains("cannot lock ref") || text.contains("unable to update local ref")
            || (text.contains("Unable to create") && text.contains(".lock"))
    }

    /// Resumes a continuation once: the first result wins. Holds the timer,
    /// so a run that answers in time stops it.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private var timerTask: Task<Void, Never>?

        var timer: Task<Void, Never>? {
            get { lock.lock(); defer { lock.unlock() }; return timerTask }
            set { lock.lock(); timerTask = newValue; lock.unlock() }
        }

        @discardableResult
        func resume(
            _ continuation: CheckedContinuation<Result<String, StartWorkIOError>, Never>,
            with result: Result<String, StartWorkIOError>
        ) -> Bool {
            lock.lock()
            guard !done else { lock.unlock(); return false }
            done = true
            lock.unlock()
            continuation.resume(returning: result)
            return true
        }
    }
}
