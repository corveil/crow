import CrowCore
import CrowPersistence
import Foundation

/// One Corveil dispatch run this machine claimed (crow#1824), as
/// `dispatch-runs.json` keeps it.
///
/// The entry is written as soon as the claim succeeds, before anything
/// starts, and again with the session's id before the run is completed. So a
/// run Corveil delivers again, or one crowd was starting when it stopped, is
/// found here and never starts a second session.
struct DispatchLedgerEntry: Codable, Sendable, Equatable {
    enum State: String, Codable, Sendable {
        /// Claimed; the RPC that starts it hasn't answered yet.
        case starting
        /// The RPC answered; waiting for the session to exist.
        case started
        /// Completed with the session's id.
        case completed
        /// Completed with an error after the claim: the start failed or the
        /// session never appeared.
        case failed
        /// A local check failed: claimed and completed with the reason.
        case refused
        /// The operator declined it in the Inbox.
        case declined

        var finished: Bool { self != .starting && self != .started }
    }

    var runID: String
    var state: State
    var mode: String?
    var workspace: String?
    var url: String?
    var requestedBy: String?
    var source: String?
    /// The destination (a hash of its base URL and key), so a restarted crowd
    /// can complete the run with the same key.
    var destinationID: String
    var claimedAt: Date
    /// When the RPC that starts it answered. The hourly budget counts this,
    /// and a run still `starting`.
    var startedAt: Date?
    var finishedAt: Date?
    var sessionID: String?
    var sessionName: String?
    /// Why it was refused or failed.
    var error: String?
    /// Who let it through: `operator` when approved in the Inbox.
    var approvedBy: String?
    /// What the sender was told when the run's autonomy isn't in force on
    /// its session, sent with the completion as `autonomy_error`.
    var autonomyError: String? = nil
    /// Why, in full: it can name the session's pull request and local state,
    /// so it stays here.
    var autonomyDetail: String? = nil
    /// The autonomy the run asked for (`ship`, `ask`, `hold`; an older crowd wrote
    /// `full-send`, `full-stop`), so a crowd
    /// that restarts before the session appears still sets it.
    var autonomy: String? = nil
    /// The start RPC's own warning when the session opened but its agent
    /// didn't start, or a Manager opened without its prompt. Kept here in
    /// full; the sender gets a fixed `start_warning` without local paths.
    var startWarning: String? = nil
    /// The claim's run token, while the run is in flight. Corveil can require
    /// it (not the API key) on the lease's heartbeat and on the completion,
    /// so a restarted crowd, and the poll's re-send of a completion Corveil
    /// hadn't accepted, use it. Dropped once the run is finished (the service
    /// saves no token on a finished entry); never logged or shown.
    var runToken: String? = nil

    enum CodingKeys: String, CodingKey {
        case runID = "run_id", state, mode, workspace, url
        case requestedBy = "requested_by", source
        case destinationID = "destination_id"
        case claimedAt = "claimed_at", startedAt = "started_at", finishedAt = "finished_at"
        case sessionID = "session_id", sessionName = "session_name", error
        case approvedBy = "approved_by", autonomyError = "autonomy_error", autonomyDetail = "autonomy_detail"
        case autonomy, startWarning = "start_warning", runToken = "run_token"
    }
}

/// `dispatch-runs.json` in Application Support: the dispatch runs this
/// machine claimed, newest last. Finished entries past ``keep`` drop off the
/// front; an unfinished one is never dropped, nor one an hourly budget still
/// counts (started within ``budgetWindow``), so refusals, however many and on
/// whichever gateway, never push a recent start out and reset a budget. The
/// file stays bounded: past ``keep`` it holds only the last hour's starts,
/// which the budgets cap. Written atomically through a
/// temp file created 0600, so the file is never readable by others, even for
/// a moment. One that can't be decoded is logged and moved aside to
/// `dispatch-runs.json.corrupt`, not silently read as empty. Thread-safe.
final class DispatchLedger: @unchecked Sendable {
    static let fileName = "dispatch-runs.json"
    static let keep = 500
    /// How far back an hourly budget counts starts.
    static let budgetWindow: TimeInterval = 60 * 60

    /// `~/Library/Application Support/crow/dispatch-runs.json`, or a
    /// per-process scratch file under a test runner (ADR 0012).
    static var defaultURL: URL {
        if TestProcess.isRunning {
            return TestProcess.scratchDirectory("appsupport").appendingPathComponent(fileName)
        }
        return AppSupportDirectory.url.appendingPathComponent(fileName)
    }

    let url: URL
    private let log: @Sendable (String) -> Void
    private let lock = NSLock()
    private var cached: [DispatchLedgerEntry]?

    /// How many finished entries it keeps (``keep``; fewer in tests).
    let finishedKept: Int

    init(
        url: URL = DispatchLedger.defaultURL, keep: Int = DispatchLedger.keep,
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) }
    ) {
        self.url = url
        self.finishedKept = keep
        self.log = log
    }

    /// Where a ledger that couldn't be decoded is kept.
    var corruptURL: URL { url.appendingPathExtension("corrupt") }

    func entries() -> [DispatchLedgerEntry] {
        lock.lock(); defer { lock.unlock() }
        return loadLocked()
    }

    func entry(_ runID: String) -> DispatchLedgerEntry? {
        let id = runID.lowercased()
        return entries().last { $0.runID == id }
    }

    /// What one destination's hourly budget counts: the sessions dispatched
    /// through it that started at or after `since`, plus its runs claimed
    /// and still starting (their RPC hasn't answered, so they have no
    /// `startedAt` yet). Without those, every run one poll looks at would
    /// see the same count and together they could go past `--per-hour`.
    ///
    /// Only `destinationID`'s entries count: each destination is one org's
    /// gateway, so one org's runs never use up another org's budget, and a
    /// refusal's count never shows another org's activity.
    func budgetCount(since: Date, destinationID: String) -> Int {
        entries().filter {
            $0.destinationID == destinationID && ($0.state == .starting || ($0.startedAt ?? .distantPast) >= since)
        }.count
    }

    /// Insert or replace the entry for `entry.runID`, and write the file.
    ///
    /// The copy in memory takes the entry even when the write fails, so the
    /// hourly budget, the concurrency cap and the redelivery check keep
    /// counting it while the disk refuses; the next write that succeeds
    /// stores it. The error is still thrown, for the caller to log.
    ///
    /// Past ``keep`` finished entries, the oldest drop, except one that
    /// started within ``budgetWindow`` of `now`: ``budgetCount(since:destinationID:)``
    /// still counts it.
    func upsert(_ entry: DispatchLedgerEntry, now: Date = Date()) throws {
        lock.lock(); defer { lock.unlock() }
        var all = loadLocked()
        if let idx = all.firstIndex(where: { $0.runID == entry.runID }) {
            all[idx] = entry
        } else {
            all.append(entry)
        }
        let finished = all.filter { $0.state.finished }
        if finished.count > finishedKept {
            let counted = now.addingTimeInterval(-Self.budgetWindow)
            let drop = Set(finished.prefix(finished.count - finishedKept)
                .filter { ($0.startedAt ?? .distantPast) < counted }
                .map(\.runID))
            all.removeAll { drop.contains($0.runID) }
        }
        cached = all
        try write(all)
    }

    private func loadLocked() -> [DispatchLedgerEntry] {
        if let cached { return cached }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url) else {
            cached = []
            return []
        }
        do {
            let loaded = try decoder.decode([DispatchLedgerEntry].self, from: data)
            cached = loaded
            return loaded
        } catch {
            // Starting over loses the hour's starts (so the budget resets)
            // and any run in flight (so it isn't resumed; Corveil fails it
            // when its lease lapses). Redelivery stays safe: only a queued,
            // never-tried run is claimed. Say so, and keep the file.
            let fm = FileManager.default
            try? fm.removeItem(at: corruptURL)
            let kept = (try? fm.moveItem(at: url, to: corruptURL)) != nil
            log("[dispatch] \(Self.fileName) couldn't be read (\(error.localizedDescription)); starting a new one, "
                + "so this hour's dispatch budget starts over and runs in flight aren't resumed"
                + (kept ? ". The old file is kept as \(corruptURL.lastPathComponent)" : ""))
            cached = []
            return []
        }
    }

    private func write(_ all: [DispatchLedgerEntry]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(all)
        // A temp file opened 0600 by open(2) itself, so it is never at the
        // umask's mode, then renamed over the ledger: atomic, and the ledger
        // keeps the temp file's mode.
        let temp = url.deletingLastPathComponent().appendingPathComponent(
            ".\(Self.fileName).\(ProcessInfo.processInfo.processIdentifier).tmp")
        try? fm.removeItem(at: temp)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
        guard rename(temp.path, url.path) == 0 else {
            let code = errno
            try? fm.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
