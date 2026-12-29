import Foundation

#if canImport(SQLite3)
import SQLite3

/// Builds a temporary OpenCode database with the subset of OpenCode 1's SQLite
/// schema the reader touches (CROW-1096) — for tests that exercise
/// `OpenCodeStore` / the backfill scanner against a real database. Gated to
/// `canImport(SQLite3)` (macOS), matching the reader.
enum OpenCodeDBFixture {
    /// Create a database at `path` with the given `session` / `message` / `part`
    /// rows. A `nil` cwd/parent becomes SQL NULL.
    static func write(
        at path: String,
        sessions: [(id: String, cwd: String?, parentID: String?)],
        messages: [(id: String, sessionID: String, created: Int, data: String)] = [],
        parts: [(id: String, messageID: String, sessionID: String, data: String)] = []
    ) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
            throw NSError(domain: "OpenCodeDBFixture", code: 1)
        }
        defer { sqlite3_close(db) }

        let schema = """
        CREATE TABLE session(id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, directory TEXT,
                             title TEXT, time_created INTEGER, time_updated INTEGER);
        CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
        CREATE TABLE part(id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, data TEXT);
        """
        try exec(db, schema)

        func q(_ s: String?) -> String { s.map { "'\(sqlEscape($0))'" } ?? "NULL" }
        for s in sessions {
            try exec(db, "INSERT INTO session VALUES('\(s.id)','proj',\(q(s.parentID)),\(q(s.cwd))," +
                         "'t',1000,2000);")
        }
        for m in messages {
            try exec(db, "INSERT INTO message VALUES('\(m.id)','\(m.sessionID)',\(m.created)," +
                         "'\(sqlEscape(m.data))');")
        }
        for p in parts {
            try exec(db, "INSERT INTO part VALUES('\(p.id)','\(p.messageID)','\(p.sessionID)',0," +
                         "'\(sqlEscape(p.data))');")
        }
    }

    /// The tables OpenCode 2 keeps sessions in, as 2.6.7 creates them: the columns
    /// and constraints its own schema has, less the ones nothing here fills.
    static let v2Schema = """
    CREATE TABLE session_v2(id TEXT PRIMARY KEY, project_id TEXT NOT NULL, workspace_id TEXT, parent_id TEXT,
                            fork_session_id TEXT, slug TEXT NOT NULL, directory TEXT NOT NULL, path TEXT, title TEXT,
                            version TEXT NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL);
    CREATE TABLE session_message(id TEXT PRIMARY KEY, session_id TEXT NOT NULL, type TEXT NOT NULL,
                                 seq INTEGER NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL,
                                 data TEXT NOT NULL);
    CREATE UNIQUE INDEX session_message_session_seq_idx ON session_message(session_id, seq);
    CREATE TABLE kv(key TEXT PRIMARY KEY, value TEXT NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL);
    """
    /// Added by a later 2.x; before it an assistant message held its content inline.
    static let v2PartSchema = """
    CREATE TABLE session_part(message_id TEXT NOT NULL, session_id TEXT NOT NULL, ordinal INTEGER NOT NULL,
                              type TEXT NOT NULL, call_id TEXT, time_created INTEGER NOT NULL,
                              time_updated INTEGER NOT NULL, data TEXT NOT NULL, PRIMARY KEY(message_id, ordinal));
    """

    /// Add OpenCode 2's tables to the database at `path` (made if missing) and one
    /// session per entry: a user message, then an assistant one whose text and tool
    /// call are `session_part` rows, as OpenCode 2.6.7 writes them.
    static func writeV2(
        at path: String, sessions: [(id: String, cwd: String, parentID: String?)], created: Int = 1000, updated: Int = 2000
    ) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let db else { throw NSError(domain: "OpenCodeDBFixture", code: 1) }
        defer { sqlite3_close(db) }
        try exec(db, v2Schema + v2PartSchema)
        for s in sessions {
            let parent = s.parentID.map { "'\($0)'" } ?? "NULL"
            try exec(db, """
            INSERT INTO session_v2(id, project_id, parent_id, slug, directory, title, version, time_created, time_updated)
              VALUES('\(s.id)', 'global', \(parent), 'slug', '\(sqlEscape(s.cwd))', 't', '2.6.7', \(created), \(updated));
            INSERT INTO session_message VALUES('msg_\(s.id)_1', '\(s.id)', 'user', 4, \(created), \(created),
              '{"time":{"created":\(created)},"text":"ask \(s.id)"}');
            INSERT INTO session_message VALUES('msg_\(s.id)_2', '\(s.id)', 'assistant', 7, \(created), \(updated),
              '{"time":{"created":\(created),"completed":\(updated)},"agent":"build","content":[]}');
            INSERT INTO session_part VALUES('msg_\(s.id)_2', '\(s.id)', 0, 'text', NULL, \(created), \(created),
              '{"type":"text","text":"answer \(s.id)"}');
            INSERT INTO session_part VALUES('msg_\(s.id)_2', '\(s.id)', 1, 'tool', 'c1', \(created), \(updated),
              '{"type":"tool","id":"c1","name":"shell","state":{"status":"completed","input":{"command":"echo hi"}}}');
            """)
        }
    }

    static func exec(_ path: String, _ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let db else { throw NSError(domain: "OpenCodeDBFixture", code: 1) }
        defer { sqlite3_close(db) }
        try exec(db, sql)
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let message = err.map { String(cString: $0) } ?? "sqlite exec failed"
            sqlite3_free(err)
            throw NSError(domain: "OpenCodeDBFixture", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private static func sqlEscape(_ s: String) -> String { s.replacingOccurrences(of: "'", with: "''") }
}
#endif
