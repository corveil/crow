import Foundation
import CrowCore

/// Persisted data structure.
///
/// The pre-CROW-508 `issueTrackerState` blob (last-observed PR status +
/// emitted-transition dedup keys / meta) is no longer persisted: the
/// stateless "needs refine" rule derives the answer from the PR on every
/// poll, so cross-restart state isn't needed. Older `store.json` files may
/// still carry that key; JSON decoding silently ignores unknown keys, so
/// existing stores keep loading cleanly without a migration step. So does
/// `sessionGroups`, the sidebar groups an earlier Crow stored (crow#1984).
public struct StoreData: Codable, Sendable {
    public var sessions: [Session]
    public var worktrees: [SessionWorktree]
    public var links: [SessionLink]
    public var terminals: [SessionTerminal]
    /// Color-driving hook state per session, keyed by session UUID string (#367).
    /// Optional so older `store.json` files lacking the key still decode — the
    /// synthesized `Codable` tolerates a missing optional, keeping us backward
    /// compatible and avoiding the corrupt-store backup path.
    public var hookStates: [String: PersistedHookState]?
    /// Durable analytics snapshot per ended session, keyed by session UUID
    /// string (#690, ADR 0008). Optional for the same backward-compat reason
    /// as `hookStates`. Entries deliberately outlive session deletion — the
    /// scorecard's trailing-4-week baseline must survive the retention reaper.
    public var analyticsSnapshots: [String: SessionAnalyticsSnapshot]?
    /// Durable PR→session attribution per PR, keyed by PR URL (#693,
    /// ADR 0008 follow-up 5). Optional for the same backward-compat reason
    /// as `hookStates`. Entries deliberately outlive session deletion —
    /// merged-PR-per-window counts must survive the retention reaper.
    public var prAttributions: [String: PRSessionAttribution]?
    /// Manager-session weekly usage rollups (#745), keyed by week-start
    /// "yyyy-MM-dd". Optional for the same backward-compat reason as
    /// `hookStates`. Merge-only: weeks that age out of telemetry retention
    /// keep their persisted values; only weeks the DB still covers are
    /// overwritten.
    public var managerUsageWeekly: [String: ManagerWeeklyUsage]?
    /// Durable attention record per session (crow#1812), keyed by session UUID
    /// string: the session's `attention` copied when it completes, archives,
    /// has a PR merge, or is deleted. Optional for the same backward-compat
    /// reason as `hookStates`. Entries deliberately outlive session deletion,
    /// like `analyticsSnapshots`, and need no telemetry.
    public var attentionSnapshots: [String: SessionAttentionSnapshot]?
    /// Durable pre-ticket idea list (CROW-1231). Optional so older `store.json`
    /// files lacking the key still decode. Explicitly **not** visited by the
    /// session retention reaper — a parked idea must persist until acted on,
    /// unlike completed sessions which wipe after `cleanup.retentionHours`.
    public var todos: [TodoItem]?
    /// The review rounds Crow has started on each PR, keyed by PR URL
    /// (crow#1816). Optional for the same backward-compat reason as
    /// `hookStates`. The same ledger rides on the PR's `.pr` links; this copy
    /// deliberately outlives session deletion, so the retention reaper
    /// removing every review session of somebody else's PR can't reset its
    /// count.
    public var reviewRounds: [String: ReviewRoundLedger]?
    /// Each PR's review rounds, fix rounds and agent turns, keyed by PR URL
    /// (crow#1911). Optional for the same backward-compat reason as
    /// `hookStates`. Entries deliberately outlive session deletion and, unlike
    /// `reviewRounds`, are never pruned.
    public var prRoundHistory: [String: PRRoundHistory]?
    /// When crow#1817's merge modes were moved to the merge setting
    /// (crow#1977, `MergeSettingMigration`), so it happens once. Optional for
    /// the same backward-compat reason as `hookStates`. An older build that
    /// writes this store drops it, and the next start migrates again, which
    /// touches only sessions with no setting.
    public var mergeSettingsMigratedAt: Date?
    /// Since when the operator opening a terminal session is recorded in its
    /// `lastVisitedAt` (crow#1987): crowd's first start that does so. Before
    /// it, only SDK sessions' visits were, so no terminal session's idle week
    /// starts earlier. Optional for the same backward-compat reason as
    /// `hookStates`.
    public var terminalVisitsSince: Date?
    /// The Inbox cards the operator dismissed, by ``InboxDismissKind/key(_:)``.
    /// Optional for the same backward-compat reason as `hookStates`.
    public var inboxDismissals: [String: InboxDismissal]?
    /// When `store.json` could not be read and Crow started with an empty one.
    /// The sessions it held may come back with `store.json.bak`, so none is
    /// taken for deleted (``remainingSessionIDs``). Nothing in Crow clears the
    /// date. Restoring the backup, once repaired, ends that, and so does
    /// removing this field (`docs/agent-event-store.md`). Optional for the same
    /// backward-compat reason as `hookStates`.
    public var sessionsLostAt: Date?

    /// The sessions Crow still has, for deciding whose data to delete; `nil`
    /// when that can't be told from this store.
    public var remainingSessionIDs: Set<UUID>? {
        sessionsLostAt == nil ? Set(sessions.map(\.id)) : nil
    }

    public init(
        sessions: [Session] = [],
        worktrees: [SessionWorktree] = [],
        links: [SessionLink] = [],
        terminals: [SessionTerminal] = [],
        hookStates: [String: PersistedHookState]? = nil,
        analyticsSnapshots: [String: SessionAnalyticsSnapshot]? = nil,
        prAttributions: [String: PRSessionAttribution]? = nil,
        managerUsageWeekly: [String: ManagerWeeklyUsage]? = nil,
        attentionSnapshots: [String: SessionAttentionSnapshot]? = nil,
        todos: [TodoItem]? = nil,
        reviewRounds: [String: ReviewRoundLedger]? = nil,
        prRoundHistory: [String: PRRoundHistory]? = nil,
        mergeSettingsMigratedAt: Date? = nil,
        terminalVisitsSince: Date? = nil,
        inboxDismissals: [String: InboxDismissal]? = nil,
        sessionsLostAt: Date? = nil
    ) {
        self.sessions = sessions
        self.worktrees = worktrees
        self.links = links
        self.terminals = terminals
        self.hookStates = hookStates
        self.analyticsSnapshots = analyticsSnapshots
        self.prAttributions = prAttributions
        self.managerUsageWeekly = managerUsageWeekly
        self.attentionSnapshots = attentionSnapshots
        self.todos = todos
        self.reviewRounds = reviewRounds
        self.prRoundHistory = prRoundHistory
        self.mergeSettingsMigratedAt = mergeSettingsMigratedAt
        self.terminalVisitsSince = terminalVisitsSince
        self.inboxDismissals = inboxDismissals
        self.sessionsLostAt = sessionsLostAt
    }
}

/// Thread-safe JSON file store for session persistence.
///
/// Uses `NSLock` to serialize access to the in-memory `StoreData` and disk writes.
/// The `nonisolated(unsafe)` annotation on `_data` is safe because all reads and writes
/// go through the lock. An actor was not used because `mutate()` must be synchronous
/// to support callers on the MainActor without requiring `await`.
///
/// On initialization, if `store.json` is corrupt (fails to decode), the file is backed up
/// to `store.json.bak` and the store starts fresh with empty data.
///
/// Performs a one-time migration from the legacy "rm-ai-ide" application support directory
/// when no "crow" directory exists yet (via `AppSupportDirectory`).
public final class JSONStore: Sendable {
    private let fileURL: URL
    private let lock = NSLock()
    private nonisolated(unsafe) var _data: StoreData
    /// Monotonic mutation counter, bumped under `lock` for every `mutate`.
    /// Each snapshot carries the sequence it was taken at so the write path
    /// can drop stale snapshots (see `mutate`).
    private nonisolated(unsafe) var writeSeq: UInt64 = 0
    /// Serializes disk writes independently of `lock`, so the in-memory data
    /// lock is never held across the (potentially slow) encode + atomic write.
    private let writeLock = NSLock()
    /// Highest sequence already persisted, guarded by `writeLock`.
    private nonisolated(unsafe) var lastWrittenSeq: UInt64 = 0
    /// (mtime, size) of `store.json` as of our own last write/reload, or nil
    /// until we've touched it. Guarded by `writeLock`. Lets us notice a SECOND
    /// process writing the file out from under us: `JSONStore.mutate` rewrites
    /// the whole `StoreData`, so a stray external write silently clobbers our
    /// view. The daemon enforces a single writer via an flock (#759); this is
    /// the diagnostic tripwire that makes any future bypass attributable in the
    /// console the user already tails.
    private nonisolated(unsafe) var lastWrittenSignature: FileSignature?
    /// Keeps the encoded history between writes, so a small write doesn't
    /// encode it again. Guarded by `writeLock`.
    private nonisolated(unsafe) var encoder = StoreEncoder()

    /// A cheap fingerprint of `store.json` — enough to spot that *someone else*
    /// rewrote it since we last did (#759).
    private struct FileSignature: Equatable {
        let modified: Date
        let size: Int
    }

    public var data: StoreData {
        lock.lock()
        defer { lock.unlock() }
        return _data
    }

    /// On-disk location of `store.json`. Exposed so a second process (the
    /// `crowd` daemon) can watch it for external writes and `reload()`
    /// (CROW-581).
    public var storeURL: URL { fileURL }

    /// The default on-disk directory for `store.json` — the shared app-support
    /// dir, fixed regardless of any `--socket`. The daemon locks a file beside
    /// the store here to enforce a single store writer (#759).
    public static var defaultDirectory: URL { AppSupportDirectory.url }

    /// Last-modification date of `store.json`, or nil if it doesn't exist yet.
    /// Cheap change-detection for a polling reloader.
    public var storeModificationDate: Date? {
        (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate]) as? Date
    }

    /// Re-read `store.json` from disk into the in-memory snapshot, **but only
    /// when a DIFFERENT writer changed the file.** Returns `true` when a genuine
    /// external change was adopted, and `false` when the read was skipped
    /// (nothing external to adopt, or we have unpersisted in-memory writes) or
    /// the file was missing / undecodable. A missing or undecodable file leaves
    /// the current snapshot untouched.
    ///
    /// Used by the daemon's store-mtime poll to pick up writes made by another
    /// process without a restart. That poll only knows the file's mtime changed
    /// — not *who* changed it — so it fires on the daemon's OWN writes too, and
    /// the daemon is (via the #759 flock) the sole store writer in the shipping
    /// topology. Reloading our own write is not merely wasteful churn: a
    /// `mutate` appends to `_data` under `lock` and only *then* saves to disk
    /// under `writeLock`, so for a brief window `_data` is ahead of the file. A
    /// reload landing in that window would read the pre-save file and overwrite
    /// `_data` with it, dropping the just-appended record; a caller that reseeds
    /// its own in-memory model from the store (the daemon's `reseed`) then
    /// propagates that loss — surfacing as a worktree that vanishes from
    /// `list-worktrees` immediately after `add-worktree` "succeeded" under rapid
    /// session creation (CROW-1301). The two guards below make reload adopt disk
    /// ONLY for a true foreign write with nothing of ours pending.
    @discardableResult
    public func reload() -> Bool {
        // The poll calls this after our own writes too. Settle that common case
        // with a stat, before reading and decoding the whole file. Guard 2 below
        // makes the same check again, for a write of ours that lands meanwhile.
        if fileIsOurLastWrite() { return false }

        guard let raw = try? Data(contentsOf: fileURL) else { return false }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var decoded = try? decoder.decode(StoreData.self, from: raw) else { return false }
        SettledSessionMigration.apply(to: &decoded, raw: raw)
        PausedSessionMigration.apply(to: &decoded)

        writeLock.lock()
        defer { writeLock.unlock() }

        // Guard 1 — never clobber in-memory state that is ahead of disk. A
        // `mutate` bumps `writeSeq` under `lock` but advances `lastWrittenSeq`
        // (under this `writeLock`) only once its save lands; while they differ,
        // `raw` above is the pre-save file and adopting it would drop the
        // just-appended record. The pending save makes disk authoritative, and a
        // later reload can adopt a real external change once we are caught up.
        // Taking `lock` while holding `writeLock` cannot deadlock: `mutate`
        // releases `lock` before it ever acquires `writeLock`, so nothing holds
        // `lock` while waiting on `writeLock`.
        lock.lock()
        let hasUnpersistedWrites = writeSeq != lastWrittenSeq
        lock.unlock()
        if hasUnpersistedWrites { return false }

        // Guard 2 — the file is byte-for-byte our own last write, so there is
        // nothing external to adopt. Skipping keeps our own writes from driving a
        // reseed (the CROW-1301 clobber vector) while still letting a genuine
        // foreign write — which changes the (mtime, size) signature — through.
        let signature = currentSignature()
        if let expected = lastWrittenSignature, let signature, signature == expected {
            return false
        }

        // A real external change with nothing of ours pending → adopt it. This is
        // exactly the single-writer violation the tripwire watches for, so log +
        // re-baseline before overwriting our in-memory view (#759).
        detectExternalWrite(context: "reload")
        lastWrittenSignature = signature
        lock.lock()
        _data = decoded
        lock.unlock()
        return true
    }

    public init(directory: URL? = nil) {
        let dir: URL
        if let directory {
            dir = directory
        } else {
            // Test-isolation guardrail (#764, ADR 0012): a bare `JSONStore()`
            // under a test process would open the LIVE store
            // (~/Library/Application Support/crow/store.json) and a subsequent
            // full-snapshot `mutate` would wipe the developer's real sessions —
            // exactly the incident this ticket fixed. Trap loudly instead of
            // silently mutating live data. Only the default (nil-directory) path
            // is gated, so explicit-temp-dir test stores and production `crowd`
            // (never run under a test runner) are both unaffected.
            Self.trapIfConstructingLivePathUnderTests()
            dir = AppSupportDirectory.url
        }

        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("store.json")

        if let data = try? Data(contentsOf: fileURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            do {
                var decoded = try decoder.decode(StoreData.self, from: data)
                let snoozed = SettledSessionMigration.apply(to: &decoded, raw: data)
                if snoozed > 0 {
                    CrowLog.info("[JSONStore] \(snoozed) settled session(s) are now snoozed with no end time (crow#1984)")
                }
                let paused = PausedSessionMigration.apply(to: &decoded)
                if paused > 0 {
                    CrowLog.info("[JSONStore] \(paused) paused session(s) are now snoozed with no end time (crow#1987)")
                }
                self._data = decoded
            } catch {
                // Log the error so we know WHY decoding failed — this was silently wiping the store
                CrowLog.info("[JSONStore] ERROR: Failed to decode store.json: \(error.localizedDescription)")
                CrowLog.info("[JSONStore] Backing up corrupt store to store.json.bak")
                let backupURL = dir.appendingPathComponent("store.json.bak")
                try? FileManager.default.removeItem(at: backupURL)
                try? FileManager.default.copyItem(at: fileURL, to: backupURL)
                self._data = StoreData(sessionsLostAt: Date())
            }
        } else {
            let exists = FileManager.default.fileExists(atPath: fileURL.path)
            self._data = StoreData(sessionsLostAt: exists ? Date() : nil)
        }
    }

    /// Fail-fast when a `JSONStore()` with no explicit `directory:` is built
    /// inside a test process. `TestProcess.isRunning` covers the runners Crow's
    /// suites use (swift-testing via SwiftPM, the path in #764, and XCTest);
    /// none of its signals are present in the shipping `crowd`/app binaries, so
    /// production is never gated. See `docs/adr/0012-tests-never-touch-live-data.md`.
    private static func trapIfConstructingLivePathUnderTests() {
        guard TestProcess.isRunning else { return }
        fatalError("""
            JSONStore() was constructed with the default LIVE store path \
            (\(AppSupportDirectory.url.appendingPathComponent("store.json").path)) \
            under a test process. A full-store `mutate` would clobber the \
            developer's real sessions (#764). Inject an explicit temp directory \
            instead — e.g. `JSONStore.temporary()` or \
            `JSONStore(directory: NSTemporaryDirectory()…)`. See ADR 0012.
            """)
    }

    public func mutate(_ transform: (inout StoreData) -> Void) {
        // Apply the mutation and snapshot under `lock`, then release it before
        // touching disk. Holding `lock` across the encode + atomic write blocks
        // every reader (`data`) and other mutators for the full duration of the
        // I/O — exactly the contention that froze the UI when many sessions
        // updated at once (#304).
        lock.lock()
        transform(&_data)
        writeSeq &+= 1
        let mySeq = writeSeq
        let snapshot = _data
        lock.unlock()

        // Serialize writes on a separate lock so disk order matches mutation
        // order. Each save carries its sequence; a snapshot that is already
        // stale (a newer one has been written) is dropped. Because the
        // highest-sequence snapshot reflects every mutation up to that point,
        // coalescing redundant writes can never drop data.
        writeLock.lock()
        defer { writeLock.unlock() }
        guard mySeq > lastWrittenSeq else { return }
        // Before overwriting the whole file, notice if a second writer touched
        // it since our last write — otherwise its records vanish silently (#759).
        detectExternalWrite(context: "before write")
        lastWrittenSeq = mySeq
        save(snapshot)
        lastWrittenSignature = currentSignature()
    }

    /// Whether `store.json` still has the signature our last write or reload
    /// left. False until there has been one.
    private func fileIsOurLastWrite() -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let expected = lastWrittenSignature else { return false }
        return currentSignature() == expected
    }

    /// Current `(mtime, size)` fingerprint of `store.json`, or nil if it can't
    /// be stat'd (missing file / error). Diagnostic-only (#759).
    private func currentSignature() -> FileSignature? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let modified = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? Int else { return nil }
        return FileSignature(modified: modified, size: size)
    }

    /// If `store.json` changed since our last write/reload, a SECOND process is
    /// writing it — log LOUD and pid-stamped so the bypass is immediately
    /// attributable. Diagnostic only: it never alters behavior (the flock in
    /// `crowd` is the actual enforcement — #759). No-op until we've written once
    /// (`lastWrittenSignature == nil`). Must be called under `writeLock`.
    private func detectExternalWrite(context: String) {
        guard let expected = lastWrittenSignature, let actual = currentSignature(),
              actual != expected else { return }
        CrowLog.info(
            "[JSONStore] EXTERNAL WRITE DETECTED (\(context)): store.json at \(fileURL.path) "
                + "changed under pid \(getpid()) — a second writer is touching store.json "
                + "(expected mtime=\(expected.modified) size=\(expected.size), "
                + "found mtime=\(actual.modified) size=\(actual.size)). Whole-file writes mean "
                + "the losing writer's sessions vanish; only ONE crowd may write this store.")
    }

    /// Must be called under `writeLock`.
    private func save(_ data: StoreData) {
        guard let jsonData = try? encoder.encode(data) else {
            CrowLog.info("[JSONStore] ERROR: Failed to encode store data")
            return
        }
        do {
            try jsonData.write(to: fileURL, options: .atomic)
            // Restrict store file to owner-only access
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            CrowLog.info("[JSONStore] ERROR: Failed to write store.json: \(error.localizedDescription)")
        }
    }
}
