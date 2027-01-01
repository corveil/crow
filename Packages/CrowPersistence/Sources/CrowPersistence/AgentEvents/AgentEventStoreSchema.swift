import CrowCore
import Foundation

/// The event store's schema, as forward-only migrations (CROW-1619).
///
/// `PRAGMA user_version` holds how many migrations have run. Opening a store
/// runs every migration past that, each in its own transaction, and never
/// rewrites one that has shipped: a change is a new migration appended to
/// `migrations`. An index that only makes a read faster isn't one: it goes in
/// `queryIndexes`.
enum AgentEventStoreSchema {
    /// The schema version this build writes, `migrations.count`.
    static var version: Int { migrations.count }

    static let migrations: [[String]] = [
        // 1: the event log, command receipts and the projections.
        [
            // The replay window. `seq` is global across sessions; `session_seq`
            // is dense per session. `payload_json` is the event's `payload`; the
            // envelope's other fields have columns.
            """
            CREATE TABLE agent_events (
                seq INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL,
                session_seq INTEGER NOT NULL,
                event_id TEXT NOT NULL UNIQUE,
                runner_id TEXT,
                runner_seq INTEGER,
                command_id TEXT,
                turn_id TEXT,
                item_id TEXT,
                type TEXT NOT NULL,
                v INTEGER NOT NULL,
                occurred_at TEXT NOT NULL,
                stored_at REAL NOT NULL,
                payload_json TEXT NOT NULL
            )
            """,
            "CREATE UNIQUE INDEX agent_events_session_seq ON agent_events(session_id, session_seq)",
            "CREATE INDEX agent_events_session_stored ON agent_events(session_id, stored_at)",
            // One row per command id. `status` is `accepted` or `rejected`;
            // `result_session_seq` is the session's high-water once the
            // command's events were stored.
            """
            CREATE TABLE agent_command_receipts (
                command_id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                command_type TEXT NOT NULL,
                accepted_at REAL NOT NULL,
                result_session_seq INTEGER,
                status TEXT NOT NULL CHECK (status IN ('accepted', 'rejected')),
                error TEXT
            )
            """,
            "CREATE INDEX agent_command_receipts_session ON agent_command_receipts(session_id)",
            "CREATE INDEX agent_command_receipts_accepted ON agent_command_receipts(accepted_at)",
            // Projections: each an upsert by id, with the latest snapshot in
            // `payload_json` and the columns readers query by.
            """
            CREATE TABLE agent_items (
                session_id TEXT NOT NULL,
                item_id TEXT NOT NULL,
                turn_id TEXT NOT NULL,
                thread_id TEXT NOT NULL,
                parent_item_id TEXT,
                kind TEXT NOT NULL,
                status TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                created_session_seq INTEGER NOT NULL,
                updated_session_seq INTEGER NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (session_id, item_id)
            )
            """,
            "CREATE UNIQUE INDEX agent_items_ordinal ON agent_items(session_id, ordinal)",
            "CREATE INDEX agent_items_turn_status ON agent_items(session_id, turn_id, status)",
            """
            CREATE TABLE agent_turns (
                session_id TEXT NOT NULL,
                turn_id TEXT NOT NULL,
                status TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                started_at TEXT,
                ended_at TEXT,
                failure_class TEXT,
                total_input_tokens INTEGER,
                output_tokens INTEGER,
                cost_usd REAL,
                created_session_seq INTEGER NOT NULL,
                updated_session_seq INTEGER NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (session_id, turn_id)
            )
            """,
            "CREATE INDEX agent_turns_ordinal ON agent_turns(session_id, ordinal)",
            """
            CREATE TABLE agent_runtime_requests (
                session_id TEXT NOT NULL,
                request_id TEXT NOT NULL,
                turn_id TEXT NOT NULL,
                item_id TEXT,
                kind TEXT NOT NULL,
                status TEXT NOT NULL,
                response_capability TEXT NOT NULL,
                created_at TEXT NOT NULL,
                resolved_at TEXT,
                created_session_seq INTEGER NOT NULL,
                updated_session_seq INTEGER NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (session_id, request_id)
            )
            """,
            "CREATE INDEX agent_runtime_requests_status ON agent_runtime_requests(session_id, status)",
            // The status row, plus the reducer's per-session counters.
            """
            CREATE TABLE agent_session_status (
                session_id TEXT PRIMARY KEY,
                run_status TEXT,
                active_turn_id TEXT,
                latest_turn_id TEXT,
                item_count INTEGER NOT NULL,
                turn_count INTEGER NOT NULL,
                updated_session_seq INTEGER NOT NULL,
                payload_json TEXT NOT NULL
            )
            """,
            // Per session: the newest `session_seq` stored, and the newest one
            // pruned from `agent_events`.
            """
            CREATE TABLE agent_streams (
                session_id TEXT PRIMARY KEY,
                high_water INTEGER NOT NULL,
                pruned_through INTEGER NOT NULL,
                updated_at REAL NOT NULL
            )
            """,
            // Per runner: the newest event stored from it. Survives pruning, so a
            // resend of an event already pruned (or dropped as superseded) is
            // still recognized, and a reattaching runner learns where to resume.
            """
            CREATE TABLE agent_runner_cursors (
                runner_id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                last_runner_seq INTEGER NOT NULL,
                last_event_id TEXT NOT NULL,
                updated_at REAL NOT NULL
            )
            """,
            "CREATE INDEX agent_runner_cursors_session ON agent_runner_cursors(session_id)",
        ],
        // 2: tasks (crow#1695), each the latest `task.updated` snapshot. A
        // task outlives the turn that launched it, so it is its own row.
        [
            """
            CREATE TABLE agent_tasks (
                session_id TEXT NOT NULL,
                task_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                status TEXT NOT NULL,
                item_id TEXT,
                started_at TEXT NOT NULL,
                ended_at TEXT,
                created_session_seq INTEGER NOT NULL,
                updated_session_seq INTEGER NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (session_id, task_id)
            )
            """,
            "CREATE INDEX agent_tasks_status ON agent_tasks(session_id, status)",
        ],
        // 3: one thread's items by ordinal (crow#1732). A snapshot pages the
        // main conversation and each subagent's thread on their own, so a
        // subagent's items never crowd the main thread out of its page.
        [
            "CREATE INDEX agent_items_thread_ordinal ON agent_items(session_id, thread_id, ordinal)",
        ],
    ]

    /// An index that makes a read faster and changes no answer.
    struct QueryIndex: Sendable {
        let name: String
        let table: String
        let create: String

        init(_ name: String, on table: String, _ columns: String, where condition: String) {
            self.name = name
            self.table = table
            self.create = "CREATE INDEX IF NOT EXISTS \(name) ON \(table)(\(columns)) WHERE \(condition)"
        }
    }

    // SQLite reads by a partial index only when the query states the index's
    // condition, so each is written once, here, for both. They are literals,
    // not parameters: a parameter's value isn't known when it plans.

    /// The main conversation's task lists.
    static let isMainTaskList = "kind = '\(AgentItemKind.todoList.rawValue)' AND parent_item_id IS NULL"
    /// Tasks that are over. The live ones are read by `agent_tasks_status`.
    static let isEndedTask = "status != '\(AgentTaskStatus.running.rawValue)'"
    /// Turns that have reported their tokens, which one does when it ends.
    static let hasTokens = "total_input_tokens IS NOT NULL"

    /// What a snapshot reads by, so that its time follows the page and not the
    /// session's age. Without them it reads every item, task and turn.
    ///
    /// They don't raise `version`: an older crowd refuses a newer schema, and
    /// going back a version would hide every SDK session's history. An index
    /// needs no such guard: SQLite keeps it right whichever build writes. A
    /// new file gets them in `open`; an older one from
    /// `AgentEventStore.buildQueryIndexes`, after startup. A file's indexes are
    /// known by name alone, so one whose definition changes needs a new name.
    ///
    /// Each is partial, so the rows a streaming session updates over and over
    /// (its items, running tasks and open turn) aren't in it.
    static let queryIndexes = [
        QueryIndex("agent_items_task_list", on: "agent_items",
                   "session_id, updated_session_seq, ordinal", where: isMainTaskList),
        QueryIndex("agent_tasks_ended_item", on: "agent_tasks",
                   "session_id, item_id", where: isEndedTask),
        QueryIndex("agent_turns_tokens", on: "agent_turns",
                   "session_id, total_input_tokens, output_tokens", where: hasTokens),
    ]

    /// Whether the database has the index `name`.
    static func hasIndex(_ db: SQLiteConnection, _ name: String) throws -> Bool {
        try db.first("SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?", [.text(name)]) { _ in true }
            ?? false
    }

    /// Sets the connection's pragmas, then runs the migrations it lacks. A new
    /// file also gets its `queryIndexes`, which cost nothing while it is empty.
    static func open(_ db: SQLiteConnection, inMemory: Bool) throws {
        // Before any table exists, so a new file is created incremental.
        try db.run("PRAGMA auto_vacuum = INCREMENTAL")
        if !inMemory { try db.run("PRAGMA journal_mode = WAL") }
        try db.run("PRAGMA synchronous = NORMAL")
        try db.run("PRAGMA foreign_keys = ON")
        db.setBusyTimeout(milliseconds: 5_000)

        let current = Int(try db.first("PRAGMA user_version") { $0.int(0) } ?? 0)
        guard current <= version else {
            throw AgentEventStoreError.newerSchema(found: current, known: version)
        }
        for index in current..<version {
            try db.transaction(immediate: true) {
                for statement in migrations[index] { try db.run(statement) }
                // PRAGMA takes no bound parameters; this is a constant of the
                // build, never outside input.
                try db.run("PRAGMA user_version = \(index + 1)")
            }
        }
        if current == 0 {
            for index in queryIndexes { try db.run(index.create) }
        }
    }
}
