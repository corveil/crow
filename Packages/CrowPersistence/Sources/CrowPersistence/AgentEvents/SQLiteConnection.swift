import CSQLite3
import Foundation

/// A value bound to, or read from, a SQLite statement.
enum SQLiteValue: Sendable, Equatable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)

    static func text(_ value: String?) -> SQLiteValue { value.map { .text($0) } ?? .null }
    static func int(_ value: Int64?) -> SQLiteValue { value.map { .int($0) } ?? .null }
    static func int(_ value: Int?) -> SQLiteValue { value.map { .int(Int64($0)) } ?? .null }
    static func double(_ value: Double?) -> SQLiteValue { value.map { .double($0) } ?? .null }
}

/// A SQLite failure: the result code and SQLite's own message.
public struct SQLiteError: Error, Sendable, Equatable, CustomStringConvertible {
    public let code: Int32
    public let message: String

    public var description: String { "SQLite error \(code): \(message)" }
}

/// One row of a query, read by column index.
struct SQLiteRow {
    fileprivate let statement: OpaquePointer

    var columnCount: Int32 { sqlite3_column_count(statement) }

    func isNull(_ index: Int32) -> Bool {
        sqlite3_column_type(statement, index) == SQLITE_NULL
    }

    func int(_ index: Int32) -> Int64 {
        sqlite3_column_int64(statement, index)
    }

    func optionalInt(_ index: Int32) -> Int64? {
        isNull(index) ? nil : int(index)
    }

    func double(_ index: Int32) -> Double {
        sqlite3_column_double(statement, index)
    }

    func text(_ index: Int32) -> String {
        guard let bytes = sqlite3_column_text(statement, index) else { return "" }
        let count = Int(sqlite3_column_bytes(statement, index))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    func optionalText(_ index: Int32) -> String? {
        isNull(index) ? nil : text(index)
    }

    /// The column's size in bytes, as SQLite stores it.
    func byteCount(_ index: Int32) -> Int {
        Int(sqlite3_column_bytes(statement, index))
    }
}

/// One connection to a SQLite database, used from one actor.
///
/// Every statement is prepared once and cached, and every value goes in as a
/// bound parameter, never by building SQL text from it.
///
/// `@unchecked Sendable` because the actor that owns it is the only caller,
/// so its statement cache is never touched from two threads; SQLite itself is
/// opened serialized (`SQLITE_OPEN_FULLMUTEX`). Swift 6.1's region checker
/// can't see that a non-escaping closure handed the connection stays on the
/// actor.
final class SQLiteConnection: @unchecked Sendable {
    private var db: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    /// `SQLITE_TRANSIENT`: SQLite copies a bound value before the call returns.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Opens (creating if needed) the database at `path`; `:memory:` opens a
    /// private in-memory database.
    init(path: String) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let code = sqlite3_open_v2(path, &db, flags, nil)
        guard code == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open \(path)"
            sqlite3_close(db)
            db = nil
            throw SQLiteError(code: code, message: message)
        }
    }

    deinit { close() }

    var isOpen: Bool { db != nil }

    /// The text of every statement in the cache.
    var preparedSQL: [String] { Array(statements.keys) }

    /// Finalizes every cached statement and closes the handle. Safe to call twice.
    func close() {
        for statement in statements.values { sqlite3_finalize(statement) }
        statements.removeAll()
        if let db { sqlite3_close_v2(db) }
        db = nil
    }

    func setBusyTimeout(milliseconds: Int32) {
        sqlite3_busy_timeout(db, milliseconds)
    }

    /// Rows changed by the latest INSERT, UPDATE or DELETE.
    var changes: Int { Int(sqlite3_changes(db)) }

    /// The rowid (for `agent_events`, the `seq`) of the latest INSERT.
    var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(db) }

    /// Runs `sql` and discards any rows it returns.
    func run(_ sql: String, _ values: [SQLiteValue] = []) throws {
        try query(sql, values) { _ in }
    }

    /// Runs `sql` and calls `row` for each row it returns.
    func query(_ sql: String, _ values: [SQLiteValue] = [], row: (SQLiteRow) throws -> Void) throws {
        let statement = try prepare(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (offset, value) in values.enumerated() {
            try bind(value, at: Int32(offset + 1), in: statement)
        }
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return }
            guard code == SQLITE_ROW else { throw error(code) }
            try row(SQLiteRow(statement: statement))
        }
    }

    /// The first row's mapped value, or nil when `sql` returns no rows.
    func first<T>(_ sql: String, _ values: [SQLiteValue] = [], _ map: (SQLiteRow) throws -> T) throws -> T? {
        var result: T?
        try query(sql, values) { row in
            if result == nil { result = try map(row) }
        }
        return result
    }

    /// Runs `body` in a transaction: commits when it returns, rolls back when
    /// it throws. `immediate` takes the write lock up front.
    func transaction<T>(immediate: Bool, _ body: () throws -> T) throws -> T {
        try run(immediate ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let result = try body()
            try run("COMMIT")
            return result
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw SQLiteError(code: SQLITE_MISUSE, message: "the database is closed") }
        if let cached = statements[sql] { return cached }
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw error(code) }
        statements[sql] = statement
        return statement
    }

    private func bind(_ value: SQLiteValue, at index: Int32, in statement: OpaquePointer) throws {
        let code: Int32
        switch value {
        case .null: code = sqlite3_bind_null(statement, index)
        case .int(let int): code = sqlite3_bind_int64(statement, index, int)
        case .double(let double): code = sqlite3_bind_double(statement, index, double)
        case .text(let text): code = sqlite3_bind_text(statement, index, text, -1, Self.transient)
        }
        guard code == SQLITE_OK else { throw error(code) }
    }

    private func error(_ code: Int32) -> SQLiteError {
        SQLiteError(code: code, message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "the database is closed")
    }
}
