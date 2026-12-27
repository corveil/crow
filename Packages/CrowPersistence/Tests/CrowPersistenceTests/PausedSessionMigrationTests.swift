import CrowCore
import Foundation
import Testing
@testable import CrowPersistence

/// crow#1987: `paused` is no longer a status. A store that has it loads with
/// every session, the paused ones active and snoozed with no end time, however
/// many times it is loaded.
@Suite("A store with paused sessions (crow#1987)")
struct PausedSessionMigrationTests {
    typealias Settled = SettledSessionMigrationTests

    static let json = """
    {"sessions": [
      \(Settled.row(0, "paused", status: "paused", extra: "")),
      \(Settled.row(1, "paused until monday", status: "paused", extra: #","snoozedUntil":"2027-01-05T09:00:00Z","snoozedAt":"2026-12-25T00:00:00Z""#)),
      \(Settled.row(2, "active", extra: "")),
      \(Settled.row(3, "in review", status: "inReview", extra: "")),
      \(Settled.row(4, "done", status: "completed", extra: "")),
      {"id":"\(AppState.managerSessionID.uuidString)","name":"Manager","status":"paused","kind":"manager","createdAt":"2026-12-01T00:00:00Z","updatedAt":"2026-12-02T00:00:00Z"}
    ],
    "worktrees": [], "links": [], "terminals": []}
    """

    @Test func pausedSessionsAreSnoozedAndNoneIsLost() throws {
        let dir = try Settled.directory(Self.json)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sessions = JSONStore(directory: dir).data.sessions
        #expect(sessions.count == 6)
        #expect(!sessions.contains { $0.status == .paused })
        let byName = Dictionary(uniqueKeysWithValues: sessions.map { ($0.name, $0) })

        let paused = try #require(byName["paused"])
        #expect(paused.status == .active)
        #expect(paused.snoozedUntil == SessionSnooze.indefiniteUntil)
        #expect(paused.snoozedAt == ISO8601DateFormatter().date(from: "2026-12-02T00:00:00Z"))
        #expect(paused.snoozeWakeOn == SnoozePRWake.allCases)
        #expect(byName["paused until monday"]?.snoozedUntil == ISO8601DateFormatter().date(from: "2027-01-05T09:00:00Z"),
                "a snooze it already had stands")
        #expect(byName["Manager"]?.status == .active && byName["Manager"]?.isSnoozed == false)
        #expect(byName["in review"]?.status == .inReview && byName["done"]?.status == .completed)
        for name in ["active", "in review", "done"] { #expect(byName[name]?.isSnoozed == false, "\(name)") }
    }

    @Test func runningItTwiceChangesNothingAndAnUnsnoozeStays() throws {
        let dir = try Settled.directory(Self.json)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JSONStore(directory: dir)
        var again = store.data
        #expect(PausedSessionMigration.apply(to: &again) == 0)
        #expect(again.sessions.map(\.snoozedUntil) == store.data.sessions.map(\.snoozedUntil))

        store.mutate { data in
            let i = data.sessions.firstIndex { $0.name == "paused" }!
            data.sessions[i].snoozedUntil = nil
            data.sessions[i].snoozedAt = nil
        }
        let raw = try String(contentsOf: dir.appendingPathComponent("store.json"), encoding: .utf8)
        #expect(!raw.replacingOccurrences(of: " ", with: "").contains(#""status":"paused""#))
        let reloaded = JSONStore(directory: dir).data.sessions
        #expect(reloaded.count == 6)
        #expect(reloaded.first { $0.name == "paused" }?.isSnoozed == false, "not snoozed a second time")
    }
}
