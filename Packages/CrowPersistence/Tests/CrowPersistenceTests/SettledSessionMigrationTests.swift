import CrowCore
import Foundation
import Testing
@testable import CrowPersistence

/// crow#1984: Settle and the stored sidebar groups are gone. A store written
/// with them loads with every session, and an idle settled one is snoozed
/// with no end time.
@Suite("A store with settled sessions and groups (crow#1984)")
struct SettledSessionMigrationTests {
    static func id(_ n: Int) -> String { "6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A0\(n)" }

    static func row(_ n: Int, _ name: String, status: String = "active", extra: String = #","settledAt":"2026-12-24T10:00:00Z""#) -> String {
        #"{"id":"\#(id(n))","name":"\#(name)","status":"\#(status)","createdAt":"2026-12-01T00:00:00Z","updatedAt":"2026-12-02T00:00:00Z"\#(extra)}"#
    }

    /// A store directory holding `json`.
    static func directory(_ json: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: dir.appendingPathComponent("store.json"))
        return dir
    }

    static let json = """
    {"sessions": [
      \(row(0, "idle")),
      \(row(1, "working")),
      \(row(2, "asking")),
      \(row(3, "finished", status: "completed")),
      \(row(4, "snoozed", extra: #","settledAt":"2026-12-24T10:00:00Z","snoozedUntil":"2027-01-05T09:00:00Z","snoozedAt":"2026-12-25T00:00:00Z""#)),
      \(row(5, "came back", extra: #","unsettledAt":"2026-12-24T10:00:00Z","autoSettleDisabled":true"#)),
      \(row(6, "bad date", extra: #","settledAt":"soon""#)),
      \(row(7, "in review", status: "inReview"))
    ],
    "worktrees": [], "links": [], "terminals": [],
    "hookStates": {
      "\(id(0))": {"activityState": "done"},
      "\(id(1))": {"activityState": "working"},
      "\(id(2))": {"activityState": "waiting"}
    },
    "sessionGroups": {
      "groups": [{"id": "0C0FFEE0-0000-4000-8000-000000000001", "name": "By hand", "origin": "manual",
                  "createdAt": "2026-12-01T00:00:00Z"}],
      "members": {"\(id(0))": {"groupID": "0C0FFEE0-0000-4000-8000-000000000001", "placedBy": "manual"}}
    }}
    """

    @Test func idleSettledSessionsAreSnoozedAndNoneIsLost() throws {
        let dir = try Self.directory(Self.json)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JSONStore(directory: dir)
        #expect(store.data.sessions.count == 8, "every session is there")
        let byName = Dictionary(uniqueKeysWithValues: store.data.sessions.map { ($0.name, $0) })

        let settledAt = try #require(ISO8601DateFormatter().date(from: "2026-12-24T10:00:00Z"))
        for name in ["idle", "in review"] {
            let session = try #require(byName[name])
            #expect(session.snoozedUntil == SessionSnooze.indefiniteUntil, "\(name)")
            #expect(session.snoozedAt == settledAt, "\(name)")
            #expect(session.snoozeWakeOn == SnoozePRWake.allCases, "\(name)")
        }
        #expect(byName["in review"]?.status == .inReview, "the status stays")
        for name in ["working", "asking", "finished", "came back", "bad date"] {
            #expect(byName[name]?.isSnoozed == false, "\(name)")
        }
        #expect(byName["snoozed"]?.snoozedUntil == ISO8601DateFormatter().date(from: "2027-01-05T09:00:00Z"),
                "a snooze it already had stands")
    }

    @Test func theFirstWriteDropsTheOldKeysAndAnUnsnoozeStays() throws {
        let dir = try Self.directory(Self.json)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JSONStore(directory: dir)
        store.mutate { data in
            let i = data.sessions.firstIndex { $0.name == "idle" }!
            data.sessions[i].snoozedUntil = nil
            data.sessions[i].snoozedAt = nil
        }
        let raw = try String(contentsOf: dir.appendingPathComponent("store.json"), encoding: .utf8)
        for key in ["settledAt", "unsettledAt", "autoSettleDisabled", "sessionGroups"] {
            #expect(!raw.contains(key), "\(key)")
        }
        let again = JSONStore(directory: dir).data.sessions
        #expect(again.count == 8)
        #expect(again.first { $0.name == "idle" }?.isSnoozed == false, "not snoozed a second time")
        #expect(again.first { $0.name == "in review" }?.isSnoozed == true)
    }
}
