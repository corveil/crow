import CrowCore
import Foundation

/// The Corveil keys the heartbeat or the dispatch poller read from `op://`
/// references (crow#1821, crow#1824). Each service keeps its own.
///
/// A key is read once and kept until the gateway it serves answers 401 to
/// it: then only its reference is read again, and the key is used until a
/// read replaces it, so its gateway keeps its backoff (a vault that still
/// holds the revoked key costs one read per 401, not a gateway polled anew).
/// A read that fails (1Password locked, say) never drops a key read before,
/// and a key is never read again because another gateway's was rejected. So
/// one gateway's rejected key or unreadable reference leaves every other
/// gateway's key, and what it sends, alone. A reference whose last read
/// failed is read again every ``retry``.
///
/// ``destinations(in:)`` never reads: it builds the destinations from the
/// keys read so far and names the references to read. The services read each
/// reference in its own background task (``readOffActor(_:)``), one at a time
/// per reference, and their passes don't wait for the reads: `op read` can
/// take its full timeout, and how long one gateway's reference takes never
/// holds up the read of another's. In memory only, like the destinations
/// that hold the keys. Thread-safe.
final class GatewayKeys: @unchecked Sendable {
    private let lock = NSLock()
    /// The key last read for each reference.
    private var known: [String: String] = [:]
    /// Keys a gateway answered 401 to, bare (``bare(_:)``).
    private var rejected: Set<String> = []
    /// When each reference's last read failed.
    private var failedAt: [String: Date] = [:]
    /// When each reference was last read.
    private var readAt: [String: Date] = [:]
    private let resolve: @Sendable (String) -> String?
    private let now: @Sendable () -> Date
    let retry: TimeInterval

    init(
        resolve: @escaping @Sendable (String) -> String?, now: @escaping @Sendable () -> Date,
        retry: TimeInterval = MachineHeartbeatService.unresolvedRetry
    ) {
        self.resolve = resolve
        self.now = now
        self.retry = retry
    }

    struct Resolution<Destination> {
        var list: [Destination]
        /// An opted-in workspace has no key because its `op://` read failed.
        var unresolved: Bool
        /// The references to read now: never read, or a rejected key's, and
        /// not one whose last read failed less than ``retry`` ago.
        var toRead: Set<String>
        /// A reference has never been read: its gateway isn't known to be
        /// gone, only not read yet (crowd just started, say).
        var unread: Bool
    }

    /// The heartbeat's destinations of `config` from the keys read so far.
    /// Reads nothing.
    func destinations(in config: AppConfig) -> Resolution<MachineHeartbeatService.Destination> {
        resolution { MachineHeartbeatService.destinations(in: config, resolveSecret: $0).0 }
    }

    /// Dispatch's destinations of `config` (``DispatchDestination``), the same
    /// way. A machine key's reference that holds something else is read again
    /// every ``retry``: fixing the item in 1Password is enough.
    func dispatchDestinations(in config: AppConfig) -> Resolution<DispatchDestination> {
        var out = resolution { DispatchDestination.all(in: config, resolveSecret: $0).0 }
        let at = now()
        for workspace in config.workspaces where workspace.uploadSessionLogs {
            guard let stored = workspace.gateway?.machineKey, CorveilMachineKey.isReference(stored) else { continue }
            let reference = stored.trimmingCharacters(in: .whitespacesAndNewlines)
            let due = lock.withLock {
                guard let key = known[reference], !CorveilMachineKey.isKey(Self.bare(key)) else { return false }
                return at.timeIntervalSince(readAt[reference] ?? .distantPast) >= retry
            }
            if due { out.toRead.insert(reference) }
        }
        return out
    }

    private func resolution<D>(_ build: ((String) -> String?) -> [D]) -> Resolution<D> {
        let at = now()
        var toRead: Set<String> = []
        var failed = false, unread = false
        let list = build { reference in
            lock.withLock {
                let due = failedAt[reference].map { at.timeIntervalSince($0) >= retry } ?? true
                if let key = known[reference] {
                    if rejected.contains(Self.bare(key)), due { toRead.insert(reference) }
                    return key
                }
                if failedAt[reference] != nil { failed = true } else { unread = true }
                if due { toRead.insert(reference) }
                return nil
            }
        }
        return Resolution(list: list, unresolved: failed, toRead: toRead, unread: unread)
    }

    /// Read `reference` on a global queue, so the caller's actor isn't held
    /// while `op read` runs.
    func readOffActor(_ reference: String) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                self.read([reference])
                continuation.resume()
            }
        }
    }

    /// Read `references`, one after another. Blocks: call it off the actor.
    func read(_ references: Set<String>) {
        for reference in references.sorted() {
            let key = resolve(reference)
            let at = now()
            lock.withLock {
                readAt[reference] = at
                if let key {
                    known[reference] = key
                    rejected.remove(Self.bare(key))
                    failedAt[reference] = nil
                } else {
                    failedAt[reference] = at
                }
            }
        }
    }

    /// A gateway answered 401 to `apiKey`: the references it was read from
    /// are read again, and no other. It's used until a read replaces it.
    /// Matched bare, whichever form the vault holds: a destination's key has
    /// had its `Bearer ` scheme stripped, and a vault item may keep it.
    func reject(_ apiKey: String) {
        let key = Self.bare(apiKey)
        lock.withLock {
            if known.values.contains(where: { Self.bare($0) == key }) { _ = rejected.insert(key) }
        }
    }

    /// A key as a destination carries it: trimmed, without a `Bearer `
    /// scheme (``LogSyncCollector/stripBearer(_:)``).
    static func bare(_ value: String) -> String {
        LogSyncCollector.stripBearer(value.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
