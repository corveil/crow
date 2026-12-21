import Foundation
import Testing
import ArgumentParser
@testable import CrowCLILib

// MARK: - Session snoozes (crow#1828)

private let validUUID = "b7c1e2d3-4f5a-6789-abcd-0123456789ab"

@Test func snoozeSessionTakesExactlyOneTime() throws {
    #expect(try SnoozeSession.parse(["--session", validUUID, "--indefinitely"]).indefinitely)
    #expect(try SnoozeSession.parse(["--session", validUUID, "--for", "1h30m"]).duration == "1h30m")
    #expect(try SnoozeSession.parse(["--session", validUUID, "--until", "2026-12-22T09:00"]).until == "2026-12-22T09:00")
    for bad in [
        ["--session", validUUID],
        ["--session", validUUID, "--for", "3h", "--indefinitely"],
        ["--session", validUUID, "--until", "2026-12-22T09:00Z", "--for", "3h"],
        ["--session", validUUID, "--for", "soon"],
        ["--session", validUUID, "--until", "tomorrow"],
        ["--session", validUUID, "--indefinitely", "--wake-on", "review,merged"],
        ["--session", "not-a-uuid", "--indefinitely"],
    ] {
        #expect(throws: (any Error).self, "\(bad)") { _ = try SnoozeSession.parse(bad) }
    }
}

@Test func snoozeSessionUntilReadsAZoneOrLocalTime() throws {
    let chicago = try #require(TimeZone(identifier: "America/Chicago"))
    let utc = ISO8601DateFormatter()
    #expect(SnoozeSession.parseUntil("2026-12-22T15:00:00Z", timeZone: chicago) == utc.date(from: "2026-12-22T15:00:00Z"))
    #expect(SnoozeSession.parseUntil("2026-12-22T09:00:00-06:00") == utc.date(from: "2026-12-22T15:00:00Z"))
    #expect(SnoozeSession.parseUntil("2026-12-22T09:00", timeZone: chicago) == utc.date(from: "2026-12-22T15:00:00Z"),
            "no zone: local time")
    #expect(SnoozeSession.parseUntil("2026-12-22 09:00:30", timeZone: chicago) == utc.date(from: "2026-12-22T15:00:30Z"))
    #expect(SnoozeSession.parseUntil("12/22 9am") == nil)
}

@Test func snoozeSessionSendsUTCSecondsOrIndefinitely() throws {
    let indefinitely = try SnoozeSession.parse(["--session", validUUID, "--indefinitely", "--wake-on", "closed, review"])
    #expect(indefinitely.sentParams() == [
        "session_id": .string(validUUID), "indefinitely": .bool(true),
        "wake_on": .array([.string("review"), .string("closed")]),
    ])
    let duration = try SnoozeSession.parse(["--session", validUUID, "--for", "90m"])
    #expect(duration.sentParams() == ["session_id": .string(validUUID), "for_seconds": .double(5400)])
    let until = try SnoozeSession.parse(["--session", validUUID, "--until", "2026-12-22T09:00:00-06:00"])
    #expect(until.sentParams() == ["session_id": .string(validUUID), "until": .string("2026-12-22T15:00:00Z")])
}

@Test func unsnoozeSessionTakesASession() throws {
    #expect(try UnsnoozeSession.parse(["--session", validUUID]).session == validUUID)
    #expect(throws: (any Error).self) { _ = try UnsnoozeSession.parse([]) }
    #expect(throws: (any Error).self) { _ = try UnsnoozeSession.parse(["--session", "x"]) }
}
