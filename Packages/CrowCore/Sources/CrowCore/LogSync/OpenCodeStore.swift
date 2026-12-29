#if canImport(SQLite3)
import SQLite3
#endif
import Foundation

/// One OpenCode session read from an OpenCode SQLite database (CROW-1096): the
/// parsed row of its `session` (OpenCode 1) or `session_v2` (OpenCode 2) table. The
/// transcript is reassembled on demand (`OpenCodeStore.normalizeSession`).
public struct OpenCodeStoreSession: Sendable, Equatable {
    /// The session id (`ses_…`) — the transcript's identity and upload `{uid}`.
    public var id: String
    /// The working directory the session ran in, from the `directory` column (stored
    /// as an absolute path). `nil` only for a legacy row that persisted an empty
    /// directory — such a session is dropped, never guessed (the cwd→session
    /// attribution invariant, CROW-1089).
    public var cwd: String?
    /// The parent session id when this is a **child** (subagent / task) session.
    /// Non-empty ⇒ the session belongs to a parent — excluded from upload for parity
    /// with Claude's exclusion of `subagents/agent-*.jsonl`.
    public var parentID: String?
    /// The session title, when recorded — a metadata-name fallback.
    public var title: String?
    /// `time_created` / `time_updated` in epoch **milliseconds**.
    public var createdMs: Double?
    public var updatedMs: Double?

    public init(
        id: String, cwd: String? = nil, parentID: String? = nil,
        title: String? = nil, createdMs: Double? = nil, updatedMs: Double? = nil
    ) {
        self.id = id
        self.cwd = cwd
        self.parentID = parentID
        self.title = title
        self.createdMs = createdMs
        self.updatedMs = updatedMs
    }

    /// Whether this is a child (subagent) session — one that belongs to a parent.
    public var isChild: Bool {
        guard let parentID else { return false }
        return !parentID.isEmpty
    }
}

/// Why one OpenCode database couldn't be read (crow#2038). A database that is
/// simply absent, or holds no session for the worktree, is not a problem.
public struct OpenCodeStoreProblem: Error, Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        /// Another process holds the database. The next read may succeed.
        case locked
        /// SQLite couldn't open or read it: damaged, not a database, no
        /// permission, or a column this reader needs is gone.
        case unreadable(String)
        /// It opened, and its tables are neither OpenCode 1's nor OpenCode 2's.
        case unknownLayout(tables: [String])
    }

    public var path: String
    public var reason: Reason

    public init(path: String, reason: Reason) {
        self.path = path
        self.reason = reason
    }

    /// For a log line. Names the file and its tables, never what is in them.
    public var message: String {
        // By hand: Foundation has no `abbreviatingWithTildeInPath` on Linux.
        let home = NSHomeDirectory()
        let file = !home.isEmpty && path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
        switch reason {
        case .locked:
            return "OpenCode database \(file) is locked by another process"
        case .unreadable(let why):
            return "OpenCode database \(file) can't be read: \(why)"
        case .unknownLayout(let tables):
            let found = tables.isEmpty ? "it has no tables" : "it has \(tables.prefix(20).joined(separator: ", "))"
            return "OpenCode database \(file) has neither OpenCode 1's session tables nor OpenCode 2's: \(found)"
        }
    }
}

/// What a read of several OpenCode databases found. A problem with one database
/// doesn't hide the sessions in another, so both are returned.
public struct OpenCodeStoreRead<Value: Sendable>: Sendable {
    /// Nil when no readable database has a matching session.
    public var value: Value?
    public var problems: [OpenCodeStoreProblem]

    public init(value: Value?, problems: [OpenCodeStoreProblem] = []) {
        self.value = value
        self.problems = problems
    }

    /// Whether a database was locked: what it holds isn't known yet, so nothing
    /// read without it may be uploaded as the whole (an upload is write-once).
    public var isLocked: Bool { problems.contains { $0.reason == .locked } }
}

/// Reads OpenCode's SQLite databases and reassembles a session's rows into one
/// ordered NDJSON transcript (CROW-1096, crow#2038).
///
/// There are two layouts, told apart by the tables in the file, not by a version:
///
/// - **OpenCode 1** (1.17+): `session`, `message` and `part`. One line per message,
///   in `(time_created, id)` order, each followed by one line per part in `id` order.
/// - **OpenCode 2** (checked on 2.6.7): `session_v2` and `session_message`, in `seq`
///   order, and `session_part`. An assistant message's text and tool calls are rows
///   of `session_part`, and its own `content` is then empty, so they are put back
///   into `content` the way OpenCode's own reader does (`withParts` in its
///   `session/history.ts`). One line per message. A database last written before
///   `session_part` existed holds the content inline.
///
/// **An upgraded database has both.** OpenCode 2 copies each OpenCode 1 session into
/// its own tables, in the background, and leaves the old ones in place. See
/// `Store.sessions` for which copy is read.
///
/// In both, `directory` is the absolute cwd (attribution) and `parent_id` marks a
/// child session. Each session starts with a header line made from its row. Stored
/// `data` payloads are JSON objects and are re-serialized compact with sorted keys,
/// so the output is stable, single-line NDJSON.
///
/// **A read is whole or it is a problem.** Each database is read in one transaction,
/// so a turn or an upgrade that lands meanwhile can't mix two states, and a failed
/// query is an `OpenCodeStoreProblem`, never fewer rows.
///
/// **Platform.** The reader needs SQLite. The Crow daemon that runs the collector is
/// macOS-only, where `SQLite3` is an SDK module; on Linux (CI compiles `crowd`/`crow`
/// there but runs no daemon) the reader compiles to a no-op returning nothing, and
/// its behavioral tests are gated to `canImport(SQLite3)`.
public enum OpenCodeStore {

#if canImport(SQLite3)

    // MARK: - Enumerate sessions (backfill scan)

    /// Every session in the database, in no particular order. Used by the
    /// backfill scanner to reconstruct one `BackfillSession` per session. `[]` when
    /// there is no such file; throws an `OpenCodeStoreProblem` when it can't be read.
    public static func sessions(databasePath: String) throws -> [OpenCodeStoreSession] {
        try Store(path: databasePath)?.sessions().map(\.session) ?? []
    }

    // MARK: - Normalize (live collector: all matching sessions)

    /// Reassemble every **top-level** session in `databaseFiles` whose recorded cwd
    /// equals `cwd`, concatenated oldest first across all the databases into one
    /// NDJSON transcript bounded by `maxBytes` (CROW-1096). Child/subagent sessions
    /// and cwd-less sessions are dropped.
    public static func normalizeSessions(
        databaseFiles: [URL], cwd: String, maxBytes: Int
    ) -> OpenCodeStoreRead<NormalizedTranscript> {
        var (stores, problems) = open(databaseFiles)
        guard maxBytes > 0 else { return OpenCodeStoreRead(value: nil, problems: problems) }
        // A database that fails partway is left out as a whole and the rest is
        // reassembled again, so none of its half-read sessions stay in the output.
        while !stores.isEmpty {
            do {
                let matches = try stores.flatMap { try $0.topLevelSessions(cwd: cwd) }
                    .sorted { ($0.session.createdMs ?? 0, $0.session.id) < ($1.session.createdMs ?? 0, $1.session.id) }
                let (data, truncated) = try reassemble(matches, maxBytes: maxBytes)
                return OpenCodeStoreRead(
                    value: TranscriptNormalizer.finalize(data, truncated: truncated), problems: problems)
            } catch let problem as OpenCodeStoreProblem {
                problems.append(problem)
                stores.removeAll { $0.path == problem.path }
            } catch {
                break  // unreachable: the reader throws nothing else
            }
        }
        return OpenCodeStoreRead(value: nil, problems: problems)
    }

    // MARK: - Quiescence (live collector)

    /// The most recent write time for the cwd-matched top-level sessions in
    /// `databaseFiles` — the collector's quiescence signal (CROW-1096 review). For
    /// each matched session it takes the newest of the session row's times and its
    /// message and part rows' (those move on every new turn even if the session row
    /// itself isn't rewritten). `.distantPast` for a session with no times at all, so
    /// a nil `value` always means that no session matched.
    ///
    /// This replaces the database **file** mtime for OpenCode, which is wrong on two
    /// counts: OpenCode runs the store in WAL mode, so a commit lands in the `-wal`
    /// sidecar without bumping the main file's mtime (an in-progress session would
    /// look idle and get a premature, write-once-permanent snapshot); and one
    /// database is shared by every worktree, so the file mtime is machine-global, not
    /// this worktree's activity. A SQLite read sees WAL-committed rows, and the cwd
    /// filter scopes it to this worktree.
    public static func newestActivity(databaseFiles: [URL], cwd: String) -> OpenCodeStoreRead<Date> {
        let (stores, unopened) = open(databaseFiles)
        var problems = unopened
        var newest: Date?
        for store in stores {
            do {
                for row in try store.topLevelSessions(cwd: cwd) {
                    let written = try store.newestWriteMs(row).map { Date(timeIntervalSince1970: $0 / 1000) }
                    newest = max(newest ?? .distantPast, written ?? .distantPast)
                }
            } catch let problem as OpenCodeStoreProblem {
                problems.append(problem)
            } catch {}  // unreachable: the reader throws nothing else
        }
        return OpenCodeStoreRead(value: newest, problems: problems)
    }

    // MARK: - Normalize (backfill: one session by id)

    /// Reassemble one session (by id) from `databasePath` into an NDJSON transcript
    /// bounded by `maxBytes`. `nil` when there is no such file or session; throws an
    /// `OpenCodeStoreProblem` when the database can't be read.
    public static func normalizeSession(
        databasePath: String, sessionID: String, maxBytes: Int
    ) throws -> NormalizedTranscript? {
        guard maxBytes > 0, let store = try Store(path: databasePath) else { return nil }
        let (data, truncated) = try reassemble(store.sessions(id: sessionID), maxBytes: maxBytes)
        return TranscriptNormalizer.finalize(data, truncated: truncated)
    }

    // MARK: - Reassembly

    /// Open each database that exists. One that can't be opened is a problem.
    private static func open(_ files: [URL]) -> (stores: [Store], problems: [OpenCodeStoreProblem]) {
        var stores: [Store] = []
        var problems: [OpenCodeStoreProblem] = []
        for file in files {
            do {
                if let store = try Store(path: file.path) { stores.append(store) }
            } catch let problem as OpenCodeStoreProblem {
                problems.append(problem)
            } catch {}  // unreachable: the reader throws nothing else
        }
        return (stores, problems)
    }

    /// Emit each session (header line + its messages), honoring the byte cap. Stops
    /// — does not continue to the next session — once the cap is hit, so a truncated
    /// transcript never gains a fresh session header after the cut (CROW-1096 review).
    private static func reassemble(_ rows: [Row], maxBytes: Int) throws -> (data: Data, truncated: Bool) {
        var out = Data()
        /// Append one NDJSON line; false when it would overflow.
        func append(_ line: Data) -> Bool {
            guard out.count + line.count + 1 <= maxBytes else { return false }
            out.append(line)
            out.append(0x0A)
            return true
        }
        for row in rows {
            if let header = sessionHeaderLine(row.session), !append(header) { return (out, true) }
            guard try row.store.emitMessages(of: row, append) else { return (out, true) }
        }
        return (out, false)
    }

    /// The session row rendered as a compact NDJSON header line.
    private static func sessionHeaderLine(_ s: OpenCodeStoreSession) -> Data? {
        var obj: [String: Any] = ["id": s.id, "type": "session"]
        if let cwd = s.cwd { obj["directory"] = cwd }
        if let parentID = s.parentID { obj["parentID"] = parentID }
        if let title = s.title { obj["title"] = title }
        if let c = s.createdMs { obj["time_created"] = c }
        if let u = s.updatedMs { obj["time_updated"] = u }
        return compactJSON(obj)
    }

    /// Parse a stored `data` JSON string into an object, inject the given keys (only
    /// where absent), and re-serialize compact. Falls back to a bare object of just
    /// the injected keys when `data` is absent or not an object.
    private static func renderRow(_ data: String?, inject: [String: Any]) -> Data? {
        var obj = data.flatMap(jsonObject) ?? [:]
        for (k, v) in inject where obj[k] == nil { obj[k] = v }
        return compactJSON(obj)
    }

    // MARK: - SQLite access

    /// A session row, with the database and the tables its messages are in.
    private struct Row {
        enum Layout { case v1, v2 }
        let session: OpenCodeStoreSession
        let layout: Layout
        let store: Store
    }

    /// One open database, held in one read transaction until it is released.
    private final class Store {
        let path: String
        private let db: OpaquePointer
        private var tables: Set<String> = []
        private var hasV1: Bool { tables.isSuperset(of: ["session", "message", "part"]) }
        private var hasV2: Bool { tables.isSuperset(of: ["session_v2", "session_message"]) }

        /// Nil when there is no file at `path`.
        init?(path: String) throws {
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            self.path = path
            var handle: OpaquePointer?
            let status = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil)
            guard let handle else {
                throw OpenCodeStoreProblem(path: path, reason: .unreadable("out of memory"))
            }
            // From here on `deinit` closes it, also when this initializer throws.
            db = handle
            guard status == SQLITE_OK else { throw problem() }
            // A live OpenCode may hold the write lock, so bound the wait.
            sqlite3_busy_timeout(db, 2_000)
            guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw problem() }
            tables = Set(try query("SELECT name FROM sqlite_master WHERE type = 'table'") { columnText($0, 0) })
            guard hasV1 || hasV2 else {
                throw OpenCodeStoreProblem(path: path, reason: .unknownLayout(tables: tables.sorted()))
            }
        }

        deinit { sqlite3_close(db) }

        /// Every session, or the one named `id`.
        ///
        /// On an upgraded database a session can be in both layouts, or in one:
        /// - In both: OpenCode 2's copy, unless OpenCode 1 wrote to its own later
        ///   (the upgrade keeps `time_updated`, so a tie is an untouched copy).
        /// - Only in OpenCode 1's while the copying runs: it hasn't been reached yet.
        /// - Only in OpenCode 1's after the copying finished: started in OpenCode 1
        ///   since, or else deleted in OpenCode 2, which leaves the old row behind.
        ///   A deleted session stays deleted.
        func sessions(id: String? = nil) throws -> [Row] {
            let new = hasV2 ? try sessionRows("session_v2", .v2, id: id) : []
            guard hasV1 else { return new }
            let old = try sessionRows("session", .v1, id: id)
            guard hasV2 else { return old }

            let copied = Dictionary(new.map { ($0.session.id, $0) }, uniquingKeysWith: { first, _ in first })
            let copyingEnded = try upgradeCompletedMs()
            let onlyOld = old.filter { row in
                if let copy = copied[row.session.id] {
                    return (row.session.updatedMs ?? 0) > (copy.session.updatedMs ?? 0)
                }
                guard let copyingEnded else { return true }
                return (row.session.createdMs ?? 0) > copyingEnded
            }
            let replaced = Set(onlyOld.map(\.session.id))
            return new.filter { !replaced.contains($0.session.id) } + onlyOld
        }

        /// The top-level sessions recorded in `cwd`, path-standardized on both sides.
        func topLevelSessions(cwd: String) throws -> [Row] {
            let want = (cwd as NSString).standardizingPath
            guard !want.isEmpty else { return [] }
            return try sessions().filter {
                !$0.session.isChild && ($0.session.cwd as NSString?)?.standardizingPath == want
            }
        }

        /// The newest time any of a session's rows was written, in epoch ms.
        func newestWriteMs(_ row: Row) throws -> Double? {
            var times = [row.session.createdMs, row.session.updatedMs]
            switch row.layout {
            case .v1:
                times.append(try newest("time_created", in: "message", of: row))
                times.append(try newest("time_created", in: "part", of: row))
                if tables.contains("session_message") {
                    times.append(try newest("time_updated", in: "session_message", of: row))
                }
            case .v2:
                // A row is rewritten as its message or tool call goes on.
                times.append(try newest("time_updated", in: "session_message", of: row))
                if tables.contains("session_part") {
                    times.append(try newest("time_updated", in: "session_part", of: row))
                }
            }
            return times.compactMap { $0 }.max()
        }

        /// Hand each of a session's lines to `append`, in order, until it returns
        /// false; returns whether all of them fit.
        func emitMessages(of row: Row, _ append: (Data) -> Bool) throws -> Bool {
            let sessionID = row.session.id
            switch row.layout {
            case .v1:
                let messages = try query(
                    "SELECT id, data FROM message WHERE session_id = ? ORDER BY time_created, id", sessionID
                ) { (id: columnText($0, 0) ?? "", data: columnText($0, 1)) }
                for message in messages where !message.id.isEmpty {
                    if let line = renderRow(message.data, inject: ["id": message.id, "sessionID": sessionID]),
                       !append(line) { return false }
                    let parts = try query(
                        "SELECT id, data FROM part WHERE message_id = ? ORDER BY id", message.id
                    ) { (id: columnText($0, 0) ?? "", data: columnText($0, 1)) }
                    for part in parts where !part.id.isEmpty {
                        if let line = renderRow(
                            part.data, inject: ["id": part.id, "messageID": message.id, "sessionID": sessionID]),
                           !append(line) { return false }
                    }
                }
                // One started through OpenCode 1's preview of the new API has its
                // messages in this table only. Early versions of it had no `seq`.
                if messages.isEmpty, tables.contains("session_message") {
                    return try emitSessionMessages(sessionID, orderedBy: "time_created, id", append)
                }
            case .v2:
                return try emitSessionMessages(sessionID, orderedBy: "seq", append)
            }
            return true
        }

        private func emitSessionMessages(
            _ sessionID: String, orderedBy order: String, _ append: (Data) -> Bool
        ) throws -> Bool {
            let messages = try query(
                "SELECT id, type, data FROM session_message WHERE session_id = ? ORDER BY \(order)", sessionID
            ) { (id: columnText($0, 0) ?? "", type: columnText($0, 1) ?? "", data: columnText($0, 2)) }
            for message in messages where !message.id.isEmpty {
                var object = message.data.flatMap(jsonObject) ?? [:]
                if message.type == "assistant", tables.contains("session_part") {
                    let parts = try query(
                        "SELECT data FROM session_part WHERE message_id = ? ORDER BY ordinal", message.id
                    ) { columnText($0, 0).flatMap(jsonObject) }
                    // Parts, then what an older build wrote inline after them.
                    if !parts.isEmpty { object["content"] = parts + (object["content"] as? [Any] ?? []) }
                }
                object["id"] = message.id
                object["type"] = message.type
                object["sessionID"] = sessionID
                if let line = compactJSON(object), !append(line) { return false }
            }
            return true
        }

        /// `table` and `column` are compile-time constants, never input, so putting
        /// them into the SQL is safe; so are the names in the other queries.
        private func newest(_ column: String, in table: String, of row: Row) throws -> Double? {
            try query("SELECT MAX(\(column)) FROM \(table) WHERE session_id = ?", row.session.id) {
                columnDouble($0, 0)
            }.first
        }

        private func sessionRows(_ table: String, _ layout: Row.Layout, id: String?) throws -> [Row] {
            try query("SELECT id, directory, parent_id, title, time_created, time_updated FROM \(table)"
                      + (id == nil ? "" : " WHERE id = ?"), id) { stmt in
                guard let id = columnText(stmt, 0), !id.isEmpty else { return nil }
                return Row(
                    session: OpenCodeStoreSession(
                        id: id,
                        cwd: nonEmpty(columnText(stmt, 1)),
                        parentID: nonEmpty(columnText(stmt, 2)),
                        title: nonEmpty(columnText(stmt, 3)),
                        createdMs: columnDouble(stmt, 4),
                        updatedMs: columnDouble(stmt, 5)),
                    layout: layout, store: self)
            }
        }

        /// When OpenCode 2 finished copying the OpenCode 1 sessions; nil while it
        /// hasn't. It keeps the state as JSON under this key.
        private func upgradeCompletedMs() throws -> Double? {
            guard tables.contains("kv") else { return nil }
            // Typed, because Swift 6.1 (CI's Xcode) can't infer it through `.first`.
            let ended: [Double] = try query(
                "SELECT value, time_updated FROM kv WHERE key = ?", "migration.v1-v2"
            ) { stmt in
                guard columnText(stmt, 0).flatMap(jsonObject)?["phase"] as? String == "completed" else { return nil }
                return columnDouble(stmt, 1)
            }
            return ended.first
        }

        /// Run a query with at most one text argument. A row that `map` turns into
        /// nil is left out; any SQLite error throws.
        private func query<T>(_ sql: String, _ arg: String? = nil, _ map: (OpaquePointer) -> T?) throws -> [T] {
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK, let stmt = prepared else {
                throw problem()
            }
            defer { sqlite3_finalize(stmt) }
            if let arg { sqlite3_bind_text(stmt, 1, arg, -1, SQLITE_TRANSIENT) }
            var out: [T] = []
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_ROW: if let value = map(stmt) { out.append(value) }
                case SQLITE_DONE: return out
                default: throw problem()
                }
            }
        }

        /// The connection's last error.
        private func problem() -> OpenCodeStoreProblem {
            switch sqlite3_errcode(db) & 0xFF {
            case SQLITE_BUSY, SQLITE_LOCKED: return OpenCodeStoreProblem(path: path, reason: .locked)
            default: return OpenCodeStoreProblem(path: path, reason: .unreadable(String(cString: sqlite3_errmsg(db))))
            }
        }
    }

    private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let c = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: c)
    }

    private static func columnDouble(_ stmt: OpaquePointer, _ index: Int32) -> Double? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    // MARK: - JSON helpers

    private static func jsonObject(_ s: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
    }

    private static func compactJSON(_ obj: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

#else

    // Linux: no SQLite module. The daemon that runs the collector is macOS-only, so
    // these are never exercised in production; they exist so `crowd`/`crow` and
    // CrowCore compile on the Linux CI lane (ADR 0007). Behavioral tests are gated
    // to `canImport(SQLite3)` and run on macOS.
    public static func sessions(databasePath: String) throws -> [OpenCodeStoreSession] { [] }
    public static func newestActivity(databaseFiles: [URL], cwd: String) -> OpenCodeStoreRead<Date> {
        OpenCodeStoreRead(value: nil)
    }
    public static func normalizeSessions(
        databaseFiles: [URL], cwd: String, maxBytes: Int
    ) -> OpenCodeStoreRead<NormalizedTranscript> { OpenCodeStoreRead(value: nil) }
    public static func normalizeSession(
        databasePath: String, sessionID: String, maxBytes: Int
    ) throws -> NormalizedTranscript? { nil }

#endif
}

#if canImport(SQLite3)
/// `SQLITE_TRANSIENT` tells SQLite to copy the bound text; the Swift import doesn't
/// surface the macro, so re-declare it (the standard pattern for the C API).
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
#endif
