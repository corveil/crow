import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// Coverage for the web client's diagnostic log (crow#1801): what `web-diag`
/// stores per event, what it refuses, the size cap with its one rotated
/// generation, and the filters `crow web-diag tail` reads with.
@Suite("Web UI diagnostic log (crow#1801)")
struct WebDiagRPCSupportTests {

    private static func makeLog(maxBytes: Int = WebDiagLog.defaultMaxBytes) -> WebDiagLog {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-web-diag-\(UUID().uuidString)", isDirectory: true)
        return WebDiagLog(directory: dir, maxBytes: maxBytes)
    }

    private static func batch(
        client: String = "c-1", ua: String? = "TestAgent/1.0", _ events: [JSONValue]
    ) -> [String: JSONValue] {
        var params: [String: JSONValue] = ["client_id": .string(client), "events": .array(events)]
        if let ua { params["ua"] = .string(ua) }
        return params
    }

    private static func event(_ type: String, _ extra: [String: JSONValue] = [:]) -> JSONValue {
        var object: [String: JSONValue] = ["type": .string(type), "ts": .string("2026-12-20T10:00:00.000Z"), "t": .int(1234)]
        for (k, v) in extra { object[k] = v }
        return .object(object)
    }

    private static func lines(_ url: URL) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    // MARK: - Append

    @Test func appendsOneLinePerEventStampedWithTheBatchFields() throws {
        let log = Self.makeLog()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let result = try WebDiagRPC.ingest(
            Self.batch([Self.event("snapshot", ["dom": .int(812)]), Self.event("visibility", ["state": .string("hidden")])]),
            log: log, now: now)
        #expect(result["accepted"] == .int(2))
        #expect(result["dropped"] == .int(0))

        let stored = Self.lines(log.fileURL)
        #expect(stored.count == 2)
        let events = log.readEvents()
        #expect(events.count == 2)
        let first = try #require(events.first)
        #expect(first["type"] == .string("snapshot"))
        #expect(first["dom"] == .int(812))
        #expect(first["client_id"] == .string("c-1"))
        #expect(first["ua"] == .string("TestAgent/1.0"))
        #expect(first["t"] == .int(1234))
        #expect(first["ts"] == .string("2026-12-20T10:00:00.000Z"))
        #expect(first["received_at"]?.stringValue.flatMap(WebDiagRPC.parseISO8601) == now)
        #expect(events[1]["state"] == .string("hidden"))
    }

    @Test func theFileIsOwnerOnly() throws {
        let log = Self.makeLog()
        _ = try WebDiagRPC.ingest(Self.batch([Self.event("boot")]), log: log)
        let attributes = try FileManager.default.attributesOfItem(atPath: log.fileURL.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func dropsEventsWithoutATypeOrPastTheLineCap() throws {
        let log = Self.makeLog()
        let huge = String(repeating: "x", count: WebDiagRPC.maxEventBytes)
        let result = try WebDiagRPC.ingest(
            Self.batch([
                .string("not an object"),
                .object(["no_type": .bool(true)]),
                Self.event("big", ["pad": .string(huge)]),
                Self.event("ok"),
            ]),
            log: log)
        #expect(result["accepted"] == .int(1))
        #expect(result["dropped"] == .int(3))
        #expect(log.readEvents().map { $0["type"] } == [.string("ok")])
    }

    @Test func refusesABadClientIDOrAnOversizedBatch() {
        let log = Self.makeLog()
        #expect(throws: RPCError.self) {
            try WebDiagRPC.ingest(Self.batch(client: "bad id/../", [Self.event("boot")]), log: log)
        }
        #expect(throws: RPCError.self) {
            try WebDiagRPC.ingest(["client_id": .string("c-1")], log: log)
        }
        let tooMany = Array(repeating: Self.event("x"), count: WebDiagRPC.maxEventsPerBatch + 1)
        #expect(throws: RPCError.self) {
            try WebDiagRPC.ingest(Self.batch(tooMany), log: log)
        }
        #expect(!FileManager.default.fileExists(atPath: log.fileURL.path))
    }

    // MARK: - Cap

    @Test func rotatesPastTheCapAndKeepsOneGeneration() throws {
        let log = Self.makeLog(maxBytes: 4096)
        let pad = String(repeating: "p", count: 300)
        for i in 0..<60 {
            _ = try WebDiagRPC.ingest(Self.batch([Self.event("snapshot", ["i": .int(i), "pad": .string(pad)])]), log: log)
        }
        let fm = FileManager.default
        let size = { (url: URL) in ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0 }
        #expect(fm.fileExists(atPath: log.rotatedURL.path))
        #expect(size(log.fileURL) <= 4096)
        #expect(size(log.rotatedURL) <= 4096)
        // Only the two generations exist: nothing like `.2`.
        let names = try fm.contentsOfDirectory(atPath: log.directory.path).sorted()
        #expect(names == [WebDiagLog.fileName, WebDiagLog.fileName + ".1"])

        // The newest events survive, oldest first across both files.
        let indexes = log.readEvents().compactMap { $0["i"]?.intValue }
        #expect(indexes.last == 59)
        #expect(indexes == indexes.sorted())
        #expect(indexes.count < 60)
        let rotatedPermissions = try fm.attributesOfItem(atPath: log.rotatedURL.path)[.posixPermissions] as? NSNumber
        #expect(rotatedPermissions?.intValue == 0o600)
    }

    // MARK: - List

    @Test func listFiltersByClientPrefixTypeAndSince() throws {
        let log = Self.makeLog()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try WebDiagRPC.ingest(Self.batch(client: "aaaa-1111", [Self.event("snapshot")]), log: log, now: t0)
        _ = try WebDiagRPC.ingest(
            Self.batch(client: "bbbb-2222", ua: "iPad", [Self.event("webgl_context_lost"), Self.event("snapshot")]),
            log: log, now: t0.addingTimeInterval(600))

        let all = try WebDiagRPC.list([:], log: log, now: t0.addingTimeInterval(700))
        #expect(all["count"] == .int(3))
        #expect(all["clients"]?.arrayValue?.count == 2)

        let one = try WebDiagRPC.list(["client_id": .string("bbbb")], log: log, now: t0.addingTimeInterval(700))
        #expect(one["count"] == .int(2))
        let row = one["clients"]?.arrayValue?.first?.objectValue
        #expect(row?["client_id"] == .string("bbbb-2222"))
        #expect(row?["ua"] == .string("iPad"))
        #expect(row?["events"] == .int(2))

        let lost = try WebDiagRPC.list(["type": .string("webgl_context_lost")], log: log, now: t0.addingTimeInterval(700))
        #expect(lost["count"] == .int(1))

        let recent = try WebDiagRPC.list(["since": .string("5m")], log: log, now: t0.addingTimeInterval(700))
        #expect(recent["count"] == .int(2))
        let absolute = try WebDiagRPC.list(
            ["since": .string(WebDiagRPC.iso8601String(t0.addingTimeInterval(1)))], log: log, now: t0)
        #expect(absolute["count"] == .int(2))

        #expect(throws: RPCError.self) { try WebDiagRPC.list(["since": .string("yesterday")], log: log) }
        #expect(throws: RPCError.self) { try WebDiagRPC.list(["limit": .int(0)], log: log) }
    }

    @Test func listReturnsTheNewestLimitOldestFirst() throws {
        let log = Self.makeLog()
        _ = try WebDiagRPC.ingest(Self.batch((0..<10).map { Self.event("e", ["i": .int($0)]) }), log: log)
        let result = try WebDiagRPC.list(["limit": .int(3)], log: log)
        #expect(result["truncated"] == .bool(true))
        #expect(result["matched"] == .int(10))
        #expect(result["events"]?.arrayValue?.compactMap { $0.objectValue?["i"]?.intValue } == [7, 8, 9])
    }

    @Test func listOnAMissingFileIsEmpty() throws {
        let result = try WebDiagRPC.list([:], log: Self.makeLog())
        #expect(result["count"] == .int(0))
        #expect(result["events"] == .array([]))
    }

    @Test func parseSinceUnits() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(WebDiagRPC.parseSince("30s", now: now) == now.addingTimeInterval(-30))
        #expect(WebDiagRPC.parseSince("10m", now: now) == now.addingTimeInterval(-600))
        #expect(WebDiagRPC.parseSince("2h", now: now) == now.addingTimeInterval(-7200))
        #expect(WebDiagRPC.parseSince("1d", now: now) == now.addingTimeInterval(-86400))
        #expect(WebDiagRPC.parseSince("2026-12-20T10:00:00Z", now: now) != nil)
        #expect(WebDiagRPC.parseSince("soon", now: now) == nil)
    }
}
