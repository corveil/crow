import Foundation
import CrowCore

/// Which Codex thread a `.work` / `.job` / `.review` restart resumes
/// (CROW-1542).
///
/// These restarts used to run `codex resume --last`, which is Codex's choice:
/// the most recently updated thread for the cwd. That picked threads that were
/// not the session's conversation. In two worktrees it reopened Codex's Guardian
/// auto-review **subagent** thread, and in another it opened a thread recorded
/// for a different worktree (Codex then asked whether to switch directory).
/// Crow can't filter `--last`, so it picks the thread itself and passes the id,
/// the way Managers already resume (CROW-1281):
///
/// 1. The session's recorded `harnessConversationID` (hook capture, every
///    session kind since CROW-1476), when its rollout passes the checks below.
/// 2. Else the newest eligible rollout for the worktree, by last write.
/// 3. Else no id: the caller starts a fresh thread. Never `--last`.
///
/// A rollout is eligible when its `session_meta` (first line) says:
/// - `cwd` is this worktree (path-standardized both sides). A thread from
///   another worktree is never adopted.
/// - it is a root user thread, not a subagent (``CodexRolloutMeta/isSubagent``).
/// - `model_provider` equals this launch's provider. Same gate as the Manager's
///   by-id resume (CROW-1409): Codex ≥ 0.168 exits to the shell on a
///   cross-provider resume (CROW-1521), so a mismatch, or no provider at all,
///   is skipped. Codex through 0.166 did the same skip inside `--last`.
/// - for the scan only: it was created no earlier than the Crow session (with
///   ``creationSlack``). A rollout from before the session can't be its
///   conversation, and the bound keeps the scan to the session's lifetime.
///   The recorded id skips this check: a hook already tied it to the session.
public enum CodexSessionThread {
    /// Clock slack when comparing a rollout's creation time with the Crow
    /// session's. Crow creates the session before it launches Codex, so this
    /// only covers timestamp rounding.
    public static let creationSlack: TimeInterval = 60

    /// The thread id a restart should resume, or nil for a fresh thread.
    public static func resumeID(
        recorded: String?,
        cwd: String,
        notBefore: Date?,
        provider: String,
        sessionsDir: String
    ) -> String? {
        if let id = HarnessConversationID.sanitize(recorded) {
            if let meta = meta(conversationID: id, sessionsDir: sessionsDir) {
                if let reason = ineligibility(meta, cwd: cwd, provider: provider) {
                    CrowLog.info("[CodexSessionThread] Recorded Codex thread \(id) is not resumable here (\(reason)); looking for this worktree's newest eligible thread (CROW-1542)")
                } else {
                    return meta.id
                }
            } else {
                CrowLog.info("[CodexSessionThread] Recorded Codex thread \(id) has no readable rollout; looking for this worktree's newest eligible thread (CROW-1542)")
            }
        }
        if let newest = newestEligible(
            cwd: cwd, notBefore: notBefore, provider: provider, sessionsDir: sessionsDir) {
            return newest.id
        }
        CrowLog.info("[CodexSessionThread] No resumable Codex thread for \(cwd) under model_provider '\(provider)'; starting a fresh thread instead of `resume --last` (CROW-1542)")
        return nil
    }

    /// The parsed `session_meta` of `conversationID`'s rollout, or nil. Public
    /// for `set-runtime` (crow#1874), which checks a thread the same way
    /// before moving it to the other runtime.
    public static func meta(conversationID: String, sessionsDir: String) -> CodexRolloutMeta? {
        guard let path = CodexRollout.path(conversationID: conversationID, sessionsDir: sessionsDir),
              let line = CodexRollout.firstLine(atPath: path)
        else { return nil }
        return CodexRolloutMeta(sessionMetaLine: line)
    }

    /// The `session_meta` of `conversationID`'s rollout when Codex has
    /// archived the thread (`CodexRollout.archivedPath`), or nil. A terminal
    /// restart never resumes one: ``resumeID`` reads only `sessions`.
    public static func archivedMeta(conversationID: String, archivedDir: String) -> CodexRolloutMeta? {
        guard let path = CodexRollout.archivedPath(conversationID: conversationID, archivedDir: archivedDir),
              let line = CodexRollout.firstLine(atPath: path)
        else { return nil }
        return CodexRolloutMeta(sessionMetaLine: line)
    }

    /// The most recently written eligible rollout for `cwd`, or nil.
    ///
    /// Candidates come from day directories on or after the day before
    /// `notBefore`. The day of slack covers the directory date being UTC or
    /// local time. They are ordered by file
    /// modification time, newest first, which tracks Codex's own "last
    /// updated" since a resumed thread appends to its rollout. Only the first
    /// line of each is read, and the walk stops at the first eligible one.
    static func newestEligible(
        cwd: String, notBefore: Date?, provider: String, sessionsDir: String
    ) -> CodexRolloutMeta? {
        let minDay = notBefore.map { dayKey($0.addingTimeInterval(-86_400)) }
        var candidates: [(path: String, modified: Date)] = []
        let fm = FileManager.default
        for year in subdirectories(of: sessionsDir) {
            for month in subdirectories(of: year) {
                for day in subdirectories(of: month) {
                    if let minDay, let key = dayKey(dayDir: day), key < minDay { continue }
                    guard let names = try? fm.contentsOfDirectory(atPath: day) else { continue }
                    for name in names where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") {
                        let path = (day as NSString).appendingPathComponent(name)
                        // Not `URL.resourceValues`: it caches per instance.
                        guard let attrs = try? fm.attributesOfItem(atPath: path),
                              (attrs[.type] as? FileAttributeType) == .typeRegular
                        else { continue }
                        candidates.append((path, attrs[.modificationDate] as? Date ?? .distantPast))
                    }
                }
            }
        }
        candidates.sort { $0.modified != $1.modified ? $0.modified > $1.modified : $0.path > $1.path }
        for candidate in candidates {
            guard let line = CodexRollout.firstLine(atPath: candidate.path),
                  let meta = CodexRolloutMeta(sessionMetaLine: line),
                  ineligibility(meta, cwd: cwd, provider: provider) == nil
            else { continue }
            if let notBefore, let created = meta.createdAt,
               created < notBefore.addingTimeInterval(-creationSlack) {
                continue
            }
            return meta
        }
        return nil
    }

    /// Why `meta` can't be resumed for `cwd` under `provider`, or nil when it can.
    public static func ineligibility(_ meta: CodexRolloutMeta, cwd: String, provider: String) -> String? {
        guard let recordedCwd = meta.cwd else { return "rollout records no cwd" }
        guard samePath(recordedCwd, cwd) else { return "recorded for another cwd" }
        if meta.isSubagent { return "subagent thread" }
        guard let recordedProvider = meta.modelProvider else {
            return "rollout records no model_provider; this launch uses '\(provider)'"
        }
        guard recordedProvider == provider else {
            return "recorded under model_provider '\(recordedProvider)', this launch uses '\(provider)'"
        }
        return nil
    }

    static func samePath(_ a: String, _ b: String) -> Bool {
        let sa = (a as NSString).standardizingPath, sb = (b as NSString).standardizingPath
        if sa == sb { return true }
        return (sa as NSString).resolvingSymlinksInPath == (sb as NSString).resolvingSymlinksInPath
    }

    /// `YYYY-MM-DD` for `date` in the local calendar (Codex's directory names).
    static func dayKey(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// `…/YYYY/MM/DD` → `YYYY-MM-DD`, or nil when the names aren't numeric
    /// (such a directory is never pruned).
    static func dayKey(dayDir: String) -> String? {
        let parts = (dayDir as NSString).pathComponents.suffix(3).compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return String(format: "%04d-%02d-%02d", parts[0], parts[1], parts[2])
    }

    private static func subdirectories(of path: String) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: path) else { return [] }
        return names.compactMap { name in
            let full = (path as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: full, isDirectory: &isDir) && isDir.boolValue ? full : nil
        }
    }
}

/// The fields Crow reads from a Codex rollout's first line, the
/// `session_meta` record (`SessionMeta` in `codex-rs/protocol/src/protocol.rs`).
public struct CodexRolloutMeta: Equatable, Sendable {
    /// `payload.id`, the thread id `codex resume <id>` takes.
    public var id: String
    public var cwd: String?
    public var modelProvider: String?
    /// Whether Codex marks the thread as something other than a user's root
    /// conversation:
    /// - `source` is `{"subagent": …}` (review, compact, thread spawn, …) or
    ///   `{"internal": …}` (the Guardian auto-reviewer, memory consolidation),
    ///   or a flattened `subagent…` / `internal…` string;
    /// - `thread_source` is `subagent`, `guardian_review` or
    ///   `memory_consolidation`;
    /// - `parent_thread_id` is set;
    /// - `session_id` (the root thread's id) differs from `id`.
    public var isSubagent: Bool
    /// `payload.timestamp`, when the thread was created.
    public var createdAt: Date?

    public init(id: String, cwd: String?, modelProvider: String?, isSubagent: Bool, createdAt: Date?) {
        self.id = id
        self.cwd = cwd
        self.modelProvider = modelProvider
        self.isSubagent = isSubagent
        self.createdAt = createdAt
    }

    /// Nil unless `line` is a `session_meta` record with a usable `payload.id`.
    public init?(sessionMetaLine line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              (object["type"] as? String) == "session_meta",
              let payload = object["payload"] as? [String: Any],
              let id = HarnessConversationID.sanitize(payload["id"] as? String)
        else { return nil }
        self.id = id
        self.cwd = Self.nonEmpty(payload["cwd"])
        self.modelProvider = Self.nonEmpty(payload["model_provider"])
        self.createdAt = (payload["timestamp"] as? String).flatMap(Self.parseTimestamp)
        self.isSubagent = Self.isSubagent(payload: payload, id: id)
    }

    private static let nonUserThreadSources: Set<String> = [
        "subagent", "guardian_review", "memory_consolidation",
    ]

    private static func isSubagent(payload: [String: Any], id: String) -> Bool {
        switch payload["source"] {
        case let tagged as [String: Any]:
            if tagged.keys.contains(where: { $0 == "subagent" || $0 == "internal" }) { return true }
        case let flat as String:
            let s = flat.lowercased()
            if s.hasPrefix("subagent") || s.hasPrefix("internal") { return true }
        default:
            break
        }
        if let threadSource = nonEmpty(payload["thread_source"]),
           nonUserThreadSources.contains(threadSource.lowercased()) {
            return true
        }
        if nonEmpty(payload["parent_thread_id"]) != nil { return true }
        if let root = nonEmpty(payload["session_id"]), root.lowercased() != id.lowercased() {
            return true
        }
        return false
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let s = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return nil }
        return s
    }

    private static func parseTimestamp(_ s: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: s) { return date }
        return ISO8601DateFormatter().date(from: s)
    }
}
