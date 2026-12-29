import Foundation
import Testing
@testable import CrowCore

#if canImport(SQLite3)
import SQLite3

/// Behavioral tests for the OpenCode database reader (CROW-1096, crow#2038). Gated to
/// `canImport(SQLite3)` — the reader is macOS-only (the Crow daemon that runs the
/// collector is macOS; Linux CI compiles a no-op stub), so these run on macOS.
@Suite struct OpenCodeStoreTests {
    private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Build a temp `opencode.db` with the OpenCode 1 schema (the columns the
    /// reader uses) and return its path plus a cleanup.
    private func makeDB() throws -> (path: String, insert: (String) -> Void, cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencode-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("opencode.db").path

        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        let schema = """
        CREATE TABLE session(id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, directory TEXT,
                             title TEXT, time_created INTEGER, time_updated INTEGER);
        CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
        CREATE TABLE part(id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, data TEXT);
        """
        #expect(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
        let handle = db
        let exec: (String) -> Void = { sql in _ = sqlite3_exec(handle, sql, nil, nil, nil) }
        return (path, exec, { sqlite3_close(handle); try? FileManager.default.removeItem(at: dir) })
    }

    /// Insert a session row. A `nil` directory/parent becomes SQL NULL.
    private func session(
        _ insert: (String) -> Void, id: String, directory: String?,
        parentID: String? = nil, title: String = "t", created: Int = 1000, updated: Int = 2000
    ) {
        func q(_ s: String?) -> String { s.map { "'\($0)'" } ?? "NULL" }
        insert("INSERT INTO session VALUES('\(id)','proj',\(q(parentID)),\(q(directory))," +
               "'\(title)',\(created),\(updated));")
    }

    private func message(_ insert: (String) -> Void, id: String, sessionID: String, created: Int, data: String) {
        insert("INSERT INTO message VALUES('\(id)','\(sessionID)',\(created),'\(data)');")
    }

    private func part(_ insert: (String) -> Void, id: String, messageID: String, sessionID: String, data: String, created: Int = 0) {
        insert("INSERT INTO part VALUES('\(id)','\(messageID)','\(sessionID)',\(created),'\(data)');")
    }

    private func lineIDs(_ data: Data) -> [String] {
        String(data: data, encoding: .utf8)!
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line -> String? in
                guard let d = line.data(using: .utf8),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
                else { return nil }
                return o["id"] as? String
            }
    }

    @Test func sessionsReadsRowsWithCwdAndParent() throws {
        let (path, insert, cleanup) = try makeDB(); defer { cleanup() }
        session(insert, id: "ses_A", directory: "/dev/ws/repo-1", title: "Fix it")
        session(insert, id: "ses_child", directory: "/dev/ws/repo-1", parentID: "ses_A")

        let rows = try OpenCodeStore.sessions(databasePath: path)
        #expect(rows.count == 2)
        let a = try #require(rows.first { $0.id == "ses_A" })
        #expect(a.cwd == "/dev/ws/repo-1")
        #expect(a.title == "Fix it")
        #expect(a.isChild == false)
        let child = try #require(rows.first { $0.id == "ses_child" })
        #expect(child.parentID == "ses_A")
        #expect(child.isChild == true)
    }

    @Test func aSessionWithNoDirectoryIsListedWithoutOneAndMatchesNoWorktree() throws {
        let (path, insert, cleanup) = try makeDB(); defer { cleanup() }
        session(insert, id: "ses_nodir", directory: nil)
        session(insert, id: "ses_empty", directory: "")

        #expect(try OpenCodeStore.sessions(databasePath: path).allSatisfy { $0.cwd == nil })
        #expect(read([path], cwd: "").value == nil)
        #expect(read([path], cwd: "/").value == nil)
    }

    @Test func normalizeSessionOrdersHeaderMessagesParts() throws {
        let (path, insert, cleanup) = try makeDB(); defer { cleanup() }
        session(insert, id: "ses_C", directory: "/dev/ws/repo-1")
        // Two messages; time_created ascending. Parts sort by id.
        message(insert, id: "msg_b001", sessionID: "ses_C", created: 10, data: #"{\"role\":\"user\"}"#)
        part(insert, id: "prt_b001a", messageID: "msg_b001", sessionID: "ses_C", data: #"{\"type\":\"text\"}"#)
        message(insert, id: "msg_b002", sessionID: "ses_C", created: 20, data: #"{\"role\":\"assistant\"}"#)
        part(insert, id: "prt_b002a", messageID: "msg_b002", sessionID: "ses_C", data: #"{\"type\":\"text\"}"#)
        part(insert, id: "prt_b002b", messageID: "msg_b002", sessionID: "ses_C", data: #"{\"type\":\"tool\"}"#)

        let t = try #require(try OpenCodeStore.normalizeSession(databasePath: path, sessionID: "ses_C", maxBytes: 1 << 20))
        #expect(lineIDs(t.data) == ["ses_C", "msg_b001", "prt_b001a", "msg_b002", "prt_b002a", "prt_b002b"])
        let text = String(data: t.data, encoding: .utf8)!
        #expect(text.hasSuffix("\n"))
        for line in text.split(separator: "\n") {
            #expect((try? JSONSerialization.jsonObject(with: Data(line.utf8))) != nil)
        }
    }

    @Test func normalizeSessionsSelectsByCwdAndExcludesChildren() throws {
        let (path, insert, cleanup) = try makeDB(); defer { cleanup() }
        session(insert, id: "ses_mine", directory: "/dev/ws/repo-1096", created: 100)
        message(insert, id: "msg_m", sessionID: "ses_mine", created: 1, data: #"{\"role\":\"user\"}"#)
        session(insert, id: "ses_other", directory: "/dev/ws/repo-999", created: 200)
        message(insert, id: "msg_o", sessionID: "ses_other", created: 1, data: #"{\"role\":\"user\"}"#)
        session(insert, id: "ses_child", directory: "/dev/ws/repo-1096", parentID: "ses_mine", created: 150)

        let t = try #require(OpenCodeStore.normalizeSessions(
            databaseFiles: [URL(fileURLWithPath: path)], cwd: "/dev/ws/repo-1096", maxBytes: 1 << 20).value)
        let ids = lineIDs(t.data)
        #expect(ids.contains("ses_mine"))
        #expect(!ids.contains("ses_other"))  // different cwd
        #expect(!ids.contains("ses_child"))  // child excluded
    }

    @Test func normalizeSessionsConcatenatesMultipleMatchesChronologically() throws {
        let (path, insert, cleanup) = try makeDB(); defer { cleanup() }
        // Two top-level sessions in the SAME worktree — a Crow session spanning two
        // `opencode` invocations. Concatenated oldest-first.
        session(insert, id: "ses_first", directory: "/w/r-1", created: 100)
        message(insert, id: "msg_1", sessionID: "ses_first", created: 1, data: #"{\"role\":\"user\"}"#)
        session(insert, id: "ses_second", directory: "/w/r-1", created: 200)
        message(insert, id: "msg_2", sessionID: "ses_second", created: 1, data: #"{\"role\":\"user\"}"#)

        let t = try #require(OpenCodeStore.normalizeSessions(
            databaseFiles: [URL(fileURLWithPath: path)], cwd: "/w/r-1", maxBytes: 1 << 20).value)
        let ids = lineIDs(t.data)
        #expect(ids.firstIndex(of: "ses_first")! < ids.firstIndex(of: "ses_second")!)
    }

    @Test func truncationStopsAndDoesNotStartNextSession() throws {
        let (path, insert, cleanup) = try makeDB(); defer { cleanup() }
        session(insert, id: "ses_1", directory: "/w/r-1", created: 100)
        message(insert, id: "msg_big", sessionID: "ses_1", created: 1,
                data: "{\\\"x\\\":\\\"\(String(repeating: "y", count: 400))\\\"}")
        session(insert, id: "ses_2", directory: "/w/r-1", created: 200)
        message(insert, id: "msg_2", sessionID: "ses_2", created: 1, data: #"{\"role\":\"user\"}"#)

        // A cap that admits ses_1's header (~90 B) but not its ~430 B message —
        // must NOT then append ses_2's header after the cut (CROW-1096 review Yellow).
        let t = try #require(OpenCodeStore.normalizeSessions(
            databaseFiles: [URL(fileURLWithPath: path)], cwd: "/w/r-1", maxBytes: 200).value)
        #expect(t.truncated == true)
        let ids = lineIDs(t.data)
        #expect(!ids.contains("ses_2"))
        for line in String(data: t.data, encoding: .utf8)!.split(separator: "\n") {
            #expect((try? JSONSerialization.jsonObject(with: Data(line.utf8))) != nil)
        }
    }

    @Test func missingDatabaseYieldsNothing() throws {
        #expect(try OpenCodeStore.sessions(databasePath: "/no/such/opencode.db").isEmpty)
        #expect(try OpenCodeStore.normalizeSession(databasePath: "/no/such.db", sessionID: "x", maxBytes: 1000) == nil)
        #expect(read(["/no/such.db"], cwd: "/w").problems.isEmpty)  // no OpenCode here isn't a problem
        #expect(OpenCodeStore.normalizeSessions(
            databaseFiles: [URL(fileURLWithPath: "/no/such.db")], cwd: "/w", maxBytes: 1000).value == nil)
    }

    // MARK: newestActivity (quiescence signal — CROW-1096 review)

    private func date(_ ms: Int) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    @Test func newestActivityTakesTheLatestWriteAcrossSessionMessagePart() throws {
        let (path, insert, cleanup) = try makeDB(); defer { cleanup() }
        session(insert, id: "ses_A", directory: "/w/r-1", created: 1_000, updated: 2_000)
        message(insert, id: "msg_a", sessionID: "ses_A", created: 5_000, data: #"{\"role\":\"user\"}"#)
        // A part written after the message — the newest write of all.
        part(insert, id: "prt_a", messageID: "msg_a", sessionID: "ses_A", data: #"{\"type\":\"text\"}"#, created: 9_000)

        let newest = try #require(OpenCodeStore.newestActivity(
            databaseFiles: [URL(fileURLWithPath: path)], cwd: "/w/r-1").value)
        #expect(newest == date(9_000))
    }

    @Test func newestActivityMovesWithMessagesEvenWhenSessionRowIsStale() throws {
        // The WAL robustness case: session.time_updated is old, but a new message
        // means the session is still active — the signal must reflect that so the
        // quiet-period gate doesn't upload a premature, write-once snapshot.
        let (path, insert, cleanup) = try makeDB(); defer { cleanup() }
        session(insert, id: "ses_A", directory: "/w/r-1", created: 1_000, updated: 1_000)
        message(insert, id: "msg_new", sessionID: "ses_A", created: 8_000, data: #"{\"role\":\"assistant\"}"#)

        let newest = try #require(OpenCodeStore.newestActivity(
            databaseFiles: [URL(fileURLWithPath: path)], cwd: "/w/r-1").value)
        #expect(newest == date(8_000)) // the message, not the stale session row
    }

    @Test func newestActivityIsScopedToTheWorktreeCwd() throws {
        let (path, insert, cleanup) = try makeDB(); defer { cleanup() }
        session(insert, id: "ses_mine", directory: "/w/r-1", created: 1_000, updated: 2_000)
        message(insert, id: "msg_mine", sessionID: "ses_mine", created: 3_000, data: #"{\"role\":\"user\"}"#)
        // A different worktree churning in the same shared DB must not count.
        session(insert, id: "ses_other", directory: "/w/r-999", created: 1_000, updated: 2_000)
        message(insert, id: "msg_other", sessionID: "ses_other", created: 99_000, data: #"{\"role\":\"user\"}"#)
        // A child of mine also doesn't count.
        session(insert, id: "ses_kid", directory: "/w/r-1", parentID: "ses_mine", created: 1_000, updated: 50_000)

        let newest = try #require(OpenCodeStore.newestActivity(
            databaseFiles: [URL(fileURLWithPath: path)], cwd: "/w/r-1").value)
        #expect(newest == date(3_000)) // only ses_mine's own writes, not the other worktree or the child
    }

    @Test func newestActivityNilWhenNothingMatches() throws {
        let (path, insert, cleanup) = try makeDB(); defer { cleanup() }
        session(insert, id: "ses_other", directory: "/w/r-999", created: 1_000, updated: 2_000)
        #expect(OpenCodeStore.newestActivity(
            databaseFiles: [URL(fileURLWithPath: path)], cwd: "/w/r-1").value == nil)
        // Missing database → nil.
        #expect(OpenCodeStore.newestActivity(
            databaseFiles: [URL(fileURLWithPath: "/no/such.db")], cwd: "/w/r-1").value == nil)
    }

    // MARK: OpenCode 2 (crow#2038)

    private func tempPath(_ name: String = "opencode.db") throws -> (path: String, cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencode-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir.appendingPathComponent(name).path, { try? FileManager.default.removeItem(at: dir) })
    }

    private func read(_ paths: [String], cwd: String, maxBytes: Int = 1 << 20) -> OpenCodeStoreRead<NormalizedTranscript> {
        OpenCodeStore.normalizeSessions(
            databaseFiles: paths.map { URL(fileURLWithPath: $0) }, cwd: cwd, maxBytes: maxBytes)
    }

    private func objects(_ t: NormalizedTranscript?) throws -> [[String: Any]] {
        try String(decoding: try #require(t).data, as: UTF8.self).split(separator: "\n").map {
            try #require(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    /// The text of an assistant line's content, or a user line's own.
    private func texts(_ lines: [[String: Any]]) -> [String] {
        lines.flatMap { line in
            (line["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }
                ?? [line["text"] as? String].compactMap { $0 }
        }
    }

    @Test func aFreshOpenCode2DatabaseReadsWithEachMessagesParts() throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        try OpenCodeDBFixture.writeV2(at: path, sessions: [
            (id: "ses_mine", cwd: "/w/r-1", parentID: nil),
            (id: "ses_kid", cwd: "/w/r-1", parentID: "ses_mine"),
            (id: "ses_other", cwd: "/w/r-2", parentID: nil),
        ])

        let rows = try OpenCodeStore.sessions(databasePath: path)
        #expect(Set(rows.map(\.id)) == ["ses_mine", "ses_kid", "ses_other"])
        #expect(rows.first { $0.id == "ses_kid" }?.isChild == true)

        let result = read([path], cwd: "/w/r-1")
        #expect(result.problems.isEmpty)
        let lines = try objects(result.value)
        #expect(lines.map { $0["type"] as? String } == ["session", "user", "assistant"])
        #expect(lines.map { $0["id"] as? String } == ["ses_mine", "msg_ses_mine_1", "msg_ses_mine_2"])
        #expect(lines.dropFirst().allSatisfy { $0["sessionID"] as? String == "ses_mine" })
        // The row's own content is empty; the text and the tool call are in `session_part`.
        let content = try #require(lines[2]["content"] as? [[String: Any]])
        #expect(content.map { $0["type"] as? String } == ["text", "tool"])
        #expect(content[0]["text"] as? String == "answer ses_mine")
        #expect(content[1]["name"] as? String == "shell")

        // By id, as backfill asks: the same lines.
        #expect(try OpenCodeStore.normalizeSession(databasePath: path, sessionID: "ses_mine", maxBytes: 1 << 20) == result.value)
    }

    /// `time_created` can tie or run backwards; `seq` is OpenCode's order.
    @Test func openCode2MessagesComeInSeqOrder() throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        try OpenCodeDBFixture.writeV2(at: path, sessions: [(id: "s", cwd: "/w", parentID: nil)])
        try OpenCodeDBFixture.exec(path, """
        INSERT INTO session_message VALUES('msg_a', 's', 'idle', 12, 1, 1, '{}'), ('msg_z', 's', 'user', 9, 5000, 5000, '{"text":"more"}');
        """)
        #expect(try objects(read([path], cwd: "/w").value).compactMap { $0["id"] as? String }
                == ["s", "msg_s_1", "msg_s_2", "msg_z", "msg_a"])
    }

    /// OpenCode reads a message as its part rows, then what is inline.
    @Test func contentInlineIsKeptBesideAndWithoutPartRows() throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        try OpenCodeDBFixture.writeV2(at: path, sessions: [(id: "s", cwd: "/w", parentID: nil)])
        try OpenCodeDBFixture.exec(path, """
        UPDATE session_message SET data = '{"content":[{"type":"text","text":"inline"}]}' WHERE id = 'msg_s_2';
        """)
        #expect(try texts(objects(read([path], cwd: "/w").value)) == ["ask s", "answer s", "inline"])

        // An OpenCode 2 from before the table existed.
        try OpenCodeDBFixture.exec(path, "DROP TABLE session_part;")
        #expect(try texts(objects(read([path], cwd: "/w").value)) == ["ask s", "inline"])
        #expect(OpenCodeStore.newestActivity(databaseFiles: [URL(fileURLWithPath: path)], cwd: "/w").value == date(2_000))
    }

    /// A long tool call rewrites its part row, not the session's.
    @Test func openCode2ActivityFollowsMessageAndPartRows() throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        try OpenCodeDBFixture.writeV2(at: path, sessions: [
            (id: "s", cwd: "/w", parentID: nil), (id: "kid", cwd: "/w", parentID: "s"), (id: "far", cwd: "/x", parentID: nil),
        ])
        func newest() -> Date? {
            OpenCodeStore.newestActivity(databaseFiles: [URL(fileURLWithPath: path)], cwd: "/w").value
        }
        #expect(newest() == date(2_000))
        try OpenCodeDBFixture.exec(path, "UPDATE session_message SET time_updated = 3000 WHERE id = 'msg_s_1';")
        #expect(newest() == date(3_000))
        try OpenCodeDBFixture.exec(path, "UPDATE session_part SET time_updated = 4000 WHERE message_id = 'msg_s_2' AND ordinal = 1;")
        #expect(newest() == date(4_000))
        try OpenCodeDBFixture.exec(path, "UPDATE session_part SET time_updated = 9000 WHERE session_id IN ('kid', 'far');")
        #expect(newest() == date(4_000))
    }

    // MARK: A database OpenCode 2 upgraded (both layouts in one file)

    /// OpenCode 1 rows `ids`, then OpenCode 2's tables with `copied` in them.
    private func upgraded(_ path: String, old ids: [String], copied: [String], completedAt: Int?) throws {
        try OpenCodeDBFixture.write(
            at: path, sessions: ids.map { (id: $0, cwd: "/w", parentID: nil) },
            messages: ids.map { (id: "msg_\($0)_v1", sessionID: $0, created: 1, data: #"{"role":"user"}"#) })
        try OpenCodeDBFixture.writeV2(at: path, sessions: copied.map { (id: $0, cwd: "/w", parentID: nil) })
        let state = completedAt == nil ? #"{"phase":"sessions","cursor":"x"}"# : #"{"phase":"completed"}"#
        try OpenCodeDBFixture.exec(path, "INSERT INTO kv VALUES('migration.v1-v2', '\(state)', 1, \(completedAt ?? 1));")
    }

    @Test func anUpgradedDatabaseReadsNewSessionsAndEachCopiedOneOnce() throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        // `new` was started in OpenCode 2, so OpenCode 1's tables never had it.
        try upgraded(path, old: ["copied"], copied: ["copied", "new"], completedAt: 5_000)
        let ids = try objects(read([path], cwd: "/w").value).compactMap { $0["id"] as? String }
        #expect(ids.filter { $0 == "copied" }.count == 1)
        #expect(ids.contains("msg_copied_2") && !ids.contains("msg_copied_v1"))
        #expect(ids.contains("new"))
        #expect(try OpenCodeStore.sessions(databasePath: path).count == 2)
    }

    @Test func whileTheUpgradeRunsASessionNotYetCopiedIsReadFromTheOldTables() throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        try upgraded(path, old: ["waiting", "copied"], copied: ["copied"], completedAt: nil)
        let ids = try objects(read([path], cwd: "/w").value).compactMap { $0["id"] as? String }
        #expect(ids.contains("msg_waiting_v1") && ids.contains("msg_copied_2"))
        #expect(try OpenCodeStore.normalizeSession(databasePath: path, sessionID: "waiting", maxBytes: 1 << 20) != nil)
    }

    /// Deleting a session in OpenCode 2 leaves its OpenCode 1 row behind.
    @Test func afterTheUpgradeADeletedSessionStaysDeletedAndALaterOpenCode1OneIsRead() throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        try upgraded(path, old: ["deleted", "later"], copied: [], completedAt: 5_000)
        try OpenCodeDBFixture.exec(path, "UPDATE session SET time_created = 6000, time_updated = 6000 WHERE id = 'later';")
        #expect(try OpenCodeStore.sessions(databasePath: path).map(\.id) == ["later"])
        #expect(try OpenCodeStore.normalizeSession(databasePath: path, sessionID: "deleted", maxBytes: 1 << 20) == nil)
    }

    @Test func aSessionContinuedInOpenCode1AfterTheUpgradeIsReadFromThere() throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        try upgraded(path, old: ["s"], copied: ["s"], completedAt: 5_000)
        try OpenCodeDBFixture.exec(path, "UPDATE session SET time_updated = 9000;")
        let ids = try objects(read([path], cwd: "/w").value).compactMap { $0["id"] as? String }
        #expect(ids == ["s", "msg_s_v1"])
    }

    /// OpenCode 1's preview of the new API wrote its messages to `session_message`,
    /// which had no `seq` at first.
    @Test func anOpenCode1SessionWithOnlySessionMessageRowsIsNotABareHeader() throws {
        let (path, insert, cleanup) = try makeDB(); defer { cleanup() }
        session(insert, id: "api", directory: "/w")
        session(insert, id: "usual", directory: "/w", created: 2000)
        message(insert, id: "msg_u", sessionID: "usual", created: 1, data: #"{"role":"user"}"#)
        insert("CREATE TABLE session_message(id TEXT, session_id TEXT, type TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);")
        insert("INSERT INTO session_message VALUES('m2','api','assistant',2,7000,'{}'), ('m1','api','user',1,1,'{}'), ('p','usual','user',1,1,'{}');")
        #expect(try objects(read([path], cwd: "/w").value).compactMap { $0["id"] as? String }
                == ["api", "m1", "m2", "usual", "msg_u"])
        #expect(OpenCodeStore.newestActivity(databaseFiles: [URL(fileURLWithPath: path)], cwd: "/w").value == date(7_000))
    }

    // MARK: Two databases: the user's and Crow's

    @Test func sessionsFromBothDatabasesAreJoinedOldestFirst() throws {
        let (user, cleanUser) = try tempPath(); defer { cleanUser() }
        let (crow, cleanCrow) = try tempPath("crow.db"); defer { cleanCrow() }
        try OpenCodeDBFixture.write(at: user, sessions: [(id: "terminal", cwd: "/w", parentID: nil)])  // created 1000
        try OpenCodeDBFixture.writeV2(at: crow, sessions: [(id: "early", cwd: "/w", parentID: nil)], created: 500, updated: 8_000)
        try OpenCodeDBFixture.exec(crow, """
        INSERT INTO session_v2(id, project_id, slug, directory, version, time_created, time_updated)
          VALUES('late', 'global', '', '/w', '2.6.7', 1500, 1500);
        """)
        let lines = try objects(read([user, crow], cwd: "/w").value)
        #expect(lines.filter { $0["type"] as? String == "session" }.compactMap { $0["id"] as? String }
                == ["early", "terminal", "late"])
        #expect(OpenCodeStore.newestActivity(
            databaseFiles: [user, crow].map { URL(fileURLWithPath: $0) }, cwd: "/w").value == date(8_000))
    }

    // MARK: Problems are not "no sessions"

    @Test func aDatabaseWithNeitherLayoutIsReportedByItsTables() throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        try OpenCodeDBFixture.exec(path, "CREATE TABLE session_v3(id TEXT); CREATE TABLE kv(key TEXT);")
        let expected = OpenCodeStoreProblem(path: path, reason: .unknownLayout(tables: ["kv", "session_v3"]))
        #expect(throws: expected) { try OpenCodeStore.sessions(databasePath: path) }
        #expect(read([path], cwd: "/w").problems == [expected])
        #expect(OpenCodeStore.newestActivity(databaseFiles: [URL(fileURLWithPath: path)], cwd: "/w").problems == [expected])
        #expect(expected.message.contains("has kv, session_v3"))

        // The file OpenCode makes before it writes the schema.
        let (empty, cleanEmpty) = try tempPath(); defer { cleanEmpty() }
        try Data().write(to: URL(fileURLWithPath: empty))
        #expect(throws: OpenCodeStoreProblem(path: empty, reason: .unknownLayout(tables: []))) {
            try OpenCodeStore.sessions(databasePath: empty)
        }
    }

    @Test func aColumnThatIsGoneIsAProblemNotAnEmptyList() throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        try OpenCodeDBFixture.writeV2(at: path, sessions: [(id: "s", cwd: "/w", parentID: nil)])
        try OpenCodeDBFixture.exec(path, "ALTER TABLE session_v2 RENAME COLUMN directory TO location;")
        let result = read([path], cwd: "/w")
        #expect(result.value == nil)
        guard case .unreadable(let why)? = result.problems.first?.reason else { Issue.record("\(result)"); return }
        #expect(why.contains("directory"))
    }

    @Test func aLockedDatabaseSaysSoAndReadsOnceTheLockIsGone() throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        try OpenCodeDBFixture.writeV2(at: path, sessions: [(id: "s", cwd: "/w", parentID: nil)])
        var holder: OpaquePointer?
        #expect(sqlite3_open(path, &holder) == SQLITE_OK)
        defer { sqlite3_close(holder) }
        #expect(sqlite3_exec(holder, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)

        let locked = read([path], cwd: "/w")
        #expect(locked.value == nil && locked.held?.reason == .locked)
        #expect(throws: OpenCodeStoreProblem(path: path, reason: .locked)) { try OpenCodeStore.sessions(databasePath: path) }

        #expect(sqlite3_exec(holder, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        #expect(read([path], cwd: "/w").value != nil)
    }

    /// OpenCode's own mode: a turn being written doesn't hold up a read, and the
    /// read sees only what was committed.
    @Test func aWALDatabaseReadsWhileAnotherConnectionWrites() throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        try OpenCodeDBFixture.writeV2(at: path, sessions: [(id: "s", cwd: "/w", parentID: nil)])
        var writer: OpaquePointer?
        #expect(sqlite3_open(path, &writer) == SQLITE_OK)
        defer { sqlite3_close(writer) }
        #expect(sqlite3_exec(writer, "PRAGMA journal_mode = WAL", nil, nil, nil) == SQLITE_OK)
        func add(_ id: String, _ seq: Int) -> Int32 {
            sqlite3_exec(writer, "INSERT INTO session_message VALUES('\(id)', 's', 'user', \(seq), 1, 1, '{}')", nil, nil, nil)
        }
        #expect(add("committed", 20) == SQLITE_OK)
        #expect(sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        #expect(add("pending", 21) == SQLITE_OK)

        let result = read([path], cwd: "/w")
        #expect(result.problems.isEmpty)
        #expect(try objects(result.value).last?["id"] as? String == "committed")
    }

    /// A client that removes the `-wal` and `-shm` files when it closes, or a copied
    /// `opencode.db`, leaves a healthy database that a read-only open can't read.
    @Test func aWALDatabaseWithoutItsSideFilesIsReadAndNotChanged() throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        let (other, cleanOther) = try tempPath("crow.db"); defer { cleanOther() }
        try walWithoutSideFiles(path)
        try OpenCodeDBFixture.writeV2(at: other, sessions: [(id: "other", cwd: "/w", parentID: nil)])
        let before = try Data(contentsOf: URL(fileURLWithPath: path))

        let result = read([path, other], cwd: "/w")
        #expect(result.problems.isEmpty)
        let ids = try objects(result.value).compactMap { $0["id"] as? String }
        #expect(ids.contains("msg_s_2") && ids.contains("msg_other_2"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == before)
    }

    private func walWithoutSideFiles(_ path: String) throws {
        try OpenCodeDBFixture.writeV2(at: path, sessions: [(id: "s", cwd: "/w", parentID: nil)])
        try OpenCodeDBFixture.exec(path, "PRAGMA journal_mode = WAL;")
        for suffix in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: path + suffix) {
            try FileManager.default.removeItem(atPath: path + suffix)
        }
    }

    /// Neither says anything about what is in the file, so neither may pass for a
    /// damaged one: the first is no permission on the file, the second a folder where
    /// SQLite can't make the side files. (Root is allowed both.)
    @Test(.enabled(if: getuid() != 0), arguments: [false, true])
    func aDatabaseThatCannotBeOpenedForNowIsHeldNotDamaged(theFolder: Bool) throws {
        let (path, cleanup) = try tempPath(); defer { cleanup() }
        try walWithoutSideFiles(path)
        let target = theFolder ? (path as NSString).deletingLastPathComponent : path
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: theFolder ? 0o555 : 0o000], ofItemAtPath: target)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target) }
        let result = read([path], cwd: "/w")
        #expect(result.value == nil && result.held?.code == "unavailable", "\(result.problems)")

        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target)
        #expect(read([path], cwd: "/w").value != nil)
    }

    @Test func aFileThatIsNotADatabaseIsReportedAndTheOtherIsStillRead() throws {
        let (bad, cleanBad) = try tempPath(); defer { cleanBad() }
        let (good, cleanGood) = try tempPath("crow.db"); defer { cleanGood() }
        try Data(String(repeating: "not a database. ", count: 100).utf8).write(to: URL(fileURLWithPath: bad))
        try OpenCodeDBFixture.writeV2(at: good, sessions: [(id: "s", cwd: "/w", parentID: nil)])

        #expect(throws: OpenCodeStoreProblem.self) { try OpenCodeStore.sessions(databasePath: bad) }
        let result = read([bad, good], cwd: "/w")
        #expect(result.problems.map(\.path) == [bad] && result.held == nil)
        #expect(try texts(objects(result.value)) == ["ask s", "answer s"])
    }

    /// Damage found only partway through must not leave half a session behind: the
    /// upload would keep it for good.
    @Test func aDatabaseDamagedPartwayGivesNothingRatherThanHalfASession() throws {
        let (bad, cleanBad) = try tempPath(); defer { cleanBad() }
        let (good, cleanGood) = try tempPath("crow.db"); defer { cleanGood() }
        try OpenCodeDBFixture.writeV2(at: bad, sessions: [(id: "hurt", cwd: "/w", parentID: nil)], created: 10)
        try OpenCodeDBFixture.writeV2(at: good, sessions: [(id: "fine", cwd: "/w", parentID: nil)])
        // The session row and its messages read; `session_part`'s root page doesn't.
        var db: OpaquePointer?
        #expect(sqlite3_open(bad, &db) == SQLITE_OK)
        func number(_ sql: String) -> Int {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            #expect(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW)
            return Int(sqlite3_column_int64(stmt, 0))
        }
        let size = number("PRAGMA page_size")
        let pages = ["session_part", "sqlite_autoindex_session_part_1"].map {
            number("SELECT rootpage FROM sqlite_master WHERE name = '\($0)'")
        }
        sqlite3_close(db)
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: bad))
        for page in pages {
            try file.seek(toOffset: UInt64((page - 1) * size))
            try file.write(contentsOf: Data(repeating: 0xFF, count: size))
        }
        try file.close()

        #expect(try OpenCodeStore.sessions(databasePath: bad).map(\.id) == ["hurt"])
        let alone = read([bad], cwd: "/w")
        #expect(alone.value == nil && alone.problems.map(\.path) == [bad])
        let both = read([bad, good], cwd: "/w")
        #expect(both.problems.map(\.path) == [bad])
        #expect(try texts(objects(both.value)) == ["ask fine", "answer fine"])
        #expect(throws: OpenCodeStoreProblem.self) {
            try OpenCodeStore.normalizeSession(databasePath: bad, sessionID: "hurt", maxBytes: 1 << 20)
        }
    }
}
#endif

/// Outside the SQLite gate, so Linux runs it too.
@Test func openCodeStoreProblemMessageShortensTheHomeFolder() {
    let home = NSHomeDirectory()
    #expect(OpenCodeStoreProblem(path: home + "/x/opencode.db", reason: .locked).message
        == "OpenCode database ~/x/opencode.db is locked by another process")
    // Another folder that merely starts with the same characters is left alone.
    #expect(OpenCodeStoreProblem(path: home + "-other/opencode.db", reason: .locked).message
        == "OpenCode database \(home)-other/opencode.db is locked by another process")
}
