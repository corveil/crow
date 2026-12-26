import CrowCore
import Foundation
import SQLite3
import Testing
@testable import CrowTelemetry

/// The analytics aggregate reads each session once instead of running a query
/// per field, and counts events from an index built after startup. These tests
/// pin that the numbers didn't move and that the index swap is safe.

// MARK: - Fixtures

private func temporaryPath() -> String {
    FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString + ".db").path
}

private func removeDatabase(_ path: String) {
    for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
}

/// A second connection to a test database.
private final class RawConnection {
    private var db: OpaquePointer?

    init(_ path: String) {
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
    }

    deinit { sqlite3_close(db) }

    func execute(_ sql: String) {
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(sql)")
    }

    /// Column `column` of every row, as text.
    func strings(_ sql: String, column: Int32 = 0) -> [String] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            Issue.record("prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            return []
        }
        defer { sqlite3_finalize(stmt) }
        var values: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            values.append(sqlite3_column_text(stmt, column).map { String(cString: $0) } ?? "")
        }
        return values
    }

    func double(_ sql: String) -> Double {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return .nan }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_double(stmt, 0) : 0
    }

    var eventIndexes: [String] {
        strings("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'events' ORDER BY name")
    }

    /// The aggregate as it was computed before the rewrite: one query per
    /// field, through the same indexes.
    func legacyAnalytics(session: UUID, window: (start: Date, end: Date)?) -> SessionAnalytics {
        let windowClause = window.map {
            " AND received_at >= \($0.start.timeIntervalSince1970) AND received_at < \($0.end.timeIntervalSince1970)"
        } ?? ""
        func sum(_ metric: String, type: String? = nil) -> Double {
            let typeClause = type.map { " AND json_extract(attributes_json, '$.' || 'type') = '\($0)'" } ?? ""
            return double("""
                SELECT COALESCE(SUM(value), 0) FROM metrics
                WHERE crow_session_id = '\(session.uuidString)' AND metric_name = 'claude_code.\(metric)'
                \(typeClause)\(windowClause)
                """)
        }
        func count(_ event: String) -> Int {
            Int(double("""
                SELECT COUNT(*) FROM events
                WHERE crow_session_id = '\(session.uuidString)' AND event_name = 'claude_code.\(event)'\(windowClause)
                """))
        }
        return SessionAnalytics(
            totalCost: sum("cost.usage"),
            inputTokens: Int(sum("token.usage", type: "input")),
            outputTokens: Int(sum("token.usage", type: "output")),
            cacheReadTokens: Int(sum("token.usage", type: "cacheRead")),
            cacheCreationTokens: Int(sum("token.usage", type: "cacheCreation")),
            activeTimeSeconds: sum("active_time.total"),
            linesAdded: Int(sum("lines_of_code.count", type: "added")),
            linesRemoved: Int(sum("lines_of_code.count", type: "removed")),
            commitCount: Int(sum("commit.count")),
            promptCount: count("user_prompt"),
            toolCallCount: count("tool_result"),
            apiRequestCount: count("api_request"),
            apiErrorCount: count("api_error"))
    }
}

/// SplitMix64, so a failure reproduces.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private let epoch = Date(timeIntervalSince1970: 1_752_000_000)
private let day: TimeInterval = 86_400

/// Metrics and events over 30 days: every counted name plus uncounted ones,
/// fractional values, and attributes that are missing, untyped, of an unknown
/// type, or typed as something other than a string.
private func fill(_ db: TelemetryDatabase, sessions: [UUID], seed: UInt64) async {
    var rng = SeededGenerator(state: seed)
    let metrics = [
        "claude_code.cost.usage", "claude_code.token.usage", "claude_code.token.usage",
        "claude_code.active_time.total", "claude_code.lines_of_code.count",
        "claude_code.commit.count", "claude_code.session.count", "other.metric",
    ]
    let attributes: [String?] = [
        nil, "{}", #"{"type":"input"}"#, #"{"type":"output"}"#, #"{"type":"cacheRead"}"#,
        #"{"type":"cacheCreation"}"#, #"{"type":"added"}"#, #"{"type":"removed"}"#,
        #"{"type":"user"}"#, #"{"type":"cli"}"#, #"{"type":"Input"}"#, #"{"type":""}"#,
        #"{"type":null}"#, #"{"type":7}"#, #"{"type":["input"]}"#, #"{"model":"input"}"#,
        #"{"model":"m","type":"input","user.email":"a\"b"}"#,
    ]
    let events = [
        "claude_code.user_prompt", "claude_code.tool_result", "claude_code.api_request",
        "claude_code.api_error", "claude_code.hook_execution_start", "user_prompt", "unknown",
    ]
    for _ in 0..<3_000 {
        await db.insertMetric(
            crowSessionID: sessions.randomElement(using: &rng)!,
            metricName: metrics.randomElement(using: &rng)!,
            value: Double.random(in: 0..<5_000, using: &rng),
            attributesJSON: attributes.randomElement(using: &rng)!,
            timestampNs: nil,
            temporality: .delta,
            // Whole days, so some rows land exactly on a window's bounds.
            receivedAt: epoch.addingTimeInterval(Double(Int.random(in: 0..<30, using: &rng)) * day))
        await db.insertEvent(
            crowSessionID: sessions.randomElement(using: &rng)!,
            eventName: events.randomElement(using: &rng)!,
            body: nil, attributesJSON: nil, severityNumber: nil, timestampNs: nil,
            receivedAt: epoch.addingTimeInterval(Double(Int.random(in: 0..<30, using: &rng)) * day))
    }
}

// MARK: - Same numbers as before

/// Exact equality, doubles included: the totals add the same rows in the same
/// order as the old queries did.
@Test(arguments: [1, 2, 3] as [UInt64])
func aggregateMatchesTheQueryPerFieldVersion(seed: UInt64) async throws {
    let path = temporaryPath()
    defer { removeDatabase(path) }
    let db = TelemetryDatabase(path: path)
    try await db.open()
    let raw = RawConnection(path)
    raw.execute("CREATE INDEX idx_events_session ON events(crow_session_id)")

    let sessions = [UUID(), UUID(), UUID()]
    let empty = UUID()
    await fill(db, sessions: sessions, seed: seed)

    let windows: [(start: Date, end: Date)?] = [
        nil,
        (epoch, epoch.addingTimeInterval(7 * day)),
        (epoch.addingTimeInterval(7 * day), epoch.addingTimeInterval(14 * day)),
        (epoch.addingTimeInterval(3.5 * day), epoch.addingTimeInterval(4.5 * day)),
        (epoch.addingTimeInterval(5 * day), epoch.addingTimeInterval(5 * day)),
        (epoch.addingTimeInterval(-7 * day), epoch),
        (epoch.addingTimeInterval(60 * day), epoch.addingTimeInterval(67 * day)),
    ]
    func compare(_ stage: String) async {
        for session in sessions + [empty] {
            for window in windows {
                let expected = raw.legacyAnalytics(session: session, window: window)
                let actual: SessionAnalytics
                if let window {
                    actual = await db.sessionAnalytics(for: session, receivedBetween: window.start, end: window.end)
                } else {
                    actual = await db.sessionAnalytics(for: session)
                }
                #expect(actual == expected, "\(stage), window \(String(describing: window))")
                if session == empty { #expect(actual.isEmpty) }
            }
        }
    }

    // Guards the comparison itself: the data reaches every field.
    let lifetime = raw.legacyAnalytics(session: sessions[0], window: nil)
    for field in Mirror(reflecting: lifetime).children {
        #expect((field.value as? Double ?? Double(field.value as? Int ?? 0)) > 0, "\(field.label ?? "")")
    }

    await compare("old index")
    #expect(await db.buildQueryIndexes())
    await compare("new index")
    await db.close()
}

/// The receiver only writes valid JSON. If a row is ever damaged, it must not
/// cost the session its other totals.
@Test func malformedAttributesLoseOnlyTheirOwnRow() async throws {
    let path = temporaryPath()
    defer { removeDatabase(path) }
    let db = TelemetryDatabase(path: path)
    try await db.open()
    let session = UUID()
    for (metric, attributes) in [
        ("claude_code.cost.usage", nil),
        ("claude_code.token.usage", #"{"type":"input"}"#),
        ("claude_code.token.usage", #"{"type":"input""#),
    ] as [(String, String?)] {
        await db.insertMetric(
            crowSessionID: session, metricName: metric, value: 5,
            attributesJSON: attributes, timestampNs: nil)
    }

    let analytics = await db.sessionAnalytics(for: session)
    #expect(analytics.totalCost == 5)
    #expect(analytics.inputTokens == 5)
    await db.close()
}

// MARK: - Query plans

@Test func analyticsReadOnlyTheirOwnSession() async throws {
    let path = temporaryPath()
    defer { removeDatabase(path) }
    let db = TelemetryDatabase(path: path)
    try await db.open()
    await db.buildQueryIndexes()
    let raw = RawConnection(path)

    for windowed in [false, true] {
        let metrics = raw.strings("EXPLAIN QUERY PLAN " + TelemetryDatabase.metricTotalsSQL(windowed: windowed), column: 3)
        #expect(metrics == ["SEARCH metrics USING INDEX idx_metrics_session (crow_session_id=?)"])

        // Covering: counts come from the index alone, no event rows.
        let events = raw.strings("EXPLAIN QUERY PLAN " + TelemetryDatabase.eventCountsSQL(windowed: windowed), column: 3)
        #expect(events.count == 1)
        #expect(events.first?.hasPrefix("SEARCH events USING COVERING INDEX idx_events_session_name_time") == true)
    }
    await db.close()
}

// MARK: - Index swap

@Test func openLeavesTheEventsIndexToTheDeferredBuild() async throws {
    let path = temporaryPath()
    defer { removeDatabase(path) }
    let db = TelemetryDatabase(path: path)
    try await db.open()
    let raw = RawConnection(path)
    #expect(raw.eventIndexes == [])

    #expect(await db.buildQueryIndexes())
    #expect(raw.eventIndexes == ["idx_events_session_name_time"])
    await db.close()

    // Reopening must not bring the old index back: it would be rebuilt, on the
    // startup path, at every launch.
    try await db.open()
    #expect(raw.eventIndexes == ["idx_events_session_name_time"])
    #expect(await db.buildQueryIndexes())
    #expect(raw.eventIndexes == ["idx_events_session_name_time"])
    await db.close()
}

/// Both indexes exist after a crash between the build and the drop, and after
/// an older crowd has opened an upgraded database.
@Test func buildDropsAnOldIndexLeftBesideTheNewOne() async throws {
    let path = temporaryPath()
    defer { removeDatabase(path) }
    let db = TelemetryDatabase(path: path)
    try await db.open()
    #expect(await db.buildQueryIndexes())
    let raw = RawConnection(path)
    raw.execute("CREATE INDEX IF NOT EXISTS idx_events_session ON events(crow_session_id)")

    #expect(await db.buildQueryIndexes())
    #expect(raw.eventIndexes == ["idx_events_session_name_time"])
    await db.close()
}

@Test func failedBuildKeepsTheOldIndexAndRecovers() async throws {
    let path = temporaryPath()
    defer { removeDatabase(path) }
    let db = TelemetryDatabase(path: path)
    try await db.open()
    let raw = RawConnection(path)
    raw.execute("CREATE INDEX idx_events_session ON events(crow_session_id)")
    let session = UUID()
    await db.insertEvent(
        crowSessionID: session, eventName: "claude_code.user_prompt", body: nil,
        attributesJSON: nil, severityNumber: nil, timestampNs: nil)

    // Another connection's write lock makes the build fail.
    raw.execute("BEGIN IMMEDIATE")
    #expect(await db.buildQueryIndexes() == false)
    raw.execute("ROLLBACK")
    #expect(raw.eventIndexes == ["idx_events_session"])
    #expect(await db.sessionAnalytics(for: session).promptCount == 1)

    #expect(await db.buildQueryIndexes())
    #expect(raw.eventIndexes == ["idx_events_session_name_time"])
    #expect(await db.sessionAnalytics(for: session).promptCount == 1)
    await db.close()
}
