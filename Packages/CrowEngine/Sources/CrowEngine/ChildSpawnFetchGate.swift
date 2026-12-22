import Foundation

/// `spawn-child`'s `git fetch` runs one at a time in each clone (crow#1834).
///
/// Every spawn fetches origin in the workspace's shared clone before it picks
/// a branch, and two fetches that overlap in one clone fail when origin has
/// moved since the last one: both update `refs/remotes/origin/main`, and the
/// second finds it changed under it (`cannot lock ref …: is at … but expected
/// …`). A spawn with no parent takes no RPC lane, and the web sidebar's
/// new-session draft sends them back to back (⌘/Ctrl+Enter), so the runner
/// queues its fetches here, per clone, in the order they come.
///
/// A fetch that still meets a ref lock (a `git fetch` crowd didn't start, in
/// a terminal or an editor) is tried once more after a short wait. Any other
/// failure is returned as it is.
public actor ChildSpawnFetchGate {
    public static let shared = ChildSpawnFetchGate()

    /// The last fetch queued in each clone, by its path.
    private var tails: [String: Task<Void, Never>] = [:]
    private let retryDelayNanoseconds: UInt64

    public init(retryDelayNanoseconds: UInt64 = 500_000_000) {
        self.retryDelayNanoseconds = retryDelayNanoseconds
    }

    /// `git <args>` in `clone`, once every fetch queued there before it is done.
    public func fetch(
        _ args: [String], in clone: String, git: @escaping WorktreeSessionSettings.Git
    ) async -> Result<String, StartWorkIOError> {
        let previous = tails[clone]
        let delay = retryDelayNanoseconds
        let mine = Task<Result<String, StartWorkIOError>, Never> {
            await previous?.value
            let first = await git(args, clone)
            guard case .failure(let error) = first, Self.isRefLockContention(error) else { return first }
            try? await Task.sleep(nanoseconds: delay)
            return await git(args, clone)
        }
        let tail = Task<Void, Never> { _ = await mine.value }
        tails[clone] = tail
        let result = await mine.value
        if tails[clone] == tail { tails[clone] = nil }
        return result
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
}
