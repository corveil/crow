import CrowEngine
import CrowIPC
import Foundation
import Testing
@testable import CrowDaemon

/// The web diagnostic log's RPCs (crow#1801), `web-diag` and `list-web-diag`,
/// through the daemon's handler map against a temporary directory: a batch
/// lands as JSONL, the cap rotates it, `list-web-diag` reads it back, and a
/// router without a log (every test router) refuses both.
@Suite("Web diagnostic log RPCs (crow#1801)")
struct WebDiagRPCHandlerTests {
    func log(maxBytes: Int = WebDiagLog.defaultMaxBytes) -> WebDiagLog {
        WebDiagLog(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("web-diag-rpc-\(UUID().uuidString)", isDirectory: true),
            maxBytes: maxBytes)
    }

    func call(_ handlers: [String: CommandRouter.Handler], _ method: String,
              _ params: [String: JSONValue] = [:]) async throws -> [String: JSONValue] {
        try await handlers[method]!(params)
    }

    func batch(_ i: Int, pad: Int = 0) -> [String: JSONValue] {
        [
            "client_id": .string("page-1"),
            "ua": .string("Mozilla/5.0 (iPad)"),
            "events": .array([.object([
                "type": .string("snapshot"), "i": .int(i), "t": .int(i * 60000),
                "ts": .string("2026-12-20T10:00:00.000Z"), "pad": .string(String(repeating: "p", count: pad)),
            ])]),
        ]
    }

    @Test func appendsThenListsTheBatch() async throws {
        let log = log()
        let handlers = makeWebDiagHandlers(log: log)
        let result = try await call(handlers, "web-diag", batch(1))
        #expect(result["accepted"] == .int(1))
        let text = try String(contentsOf: log.fileURL, encoding: .utf8)
        #expect(text.hasSuffix("\n") && text.split(separator: "\n").count == 1)

        let listed = try await call(handlers, "list-web-diag", ["client_id": .string("page")])
        #expect(listed["count"] == .int(1))
        let event = listed["events"]?.arrayValue?.first?.objectValue
        #expect(event?["client_id"] == .string("page-1"))
        #expect(event?["ua"] == .string("Mozilla/5.0 (iPad)"))
        #expect(event?["received_at"]?.stringValue != nil)
    }

    @Test func capsTheFileWithOneRotatedGeneration() async throws {
        let log = log(maxBytes: 2048)
        let handlers = makeWebDiagHandlers(log: log)
        for i in 0..<40 { _ = try await call(handlers, "web-diag", batch(i, pad: 200)) }
        let fm = FileManager.default
        let size = { (url: URL) in ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0 }
        #expect(size(log.fileURL) <= 2048)
        #expect(size(log.rotatedURL) <= 2048)
        #expect(try fm.contentsOfDirectory(atPath: log.directory.path).count == 2)
        let listed = try await call(handlers, "list-web-diag", ["limit": .int(1)])
        #expect(listed["events"]?.arrayValue?.first?.objectValue?["i"] == .int(39))
    }

    @Test func badParamsAreInvalidParams() async throws {
        let handlers = makeWebDiagHandlers(log: log())
        await #expect(throws: DaemonRPCError.self) {
            _ = try await call(handlers, "web-diag", ["events": .array([])])
        }
        await #expect(throws: DaemonRPCError.self) {
            _ = try await call(handlers, "list-web-diag", ["since": .string("later")])
        }
    }

    @Test func aRouterWithoutALogRefusesBoth() async throws {
        let handlers = makeWebDiagHandlers(log: nil)
        await #expect(throws: DaemonRPCError.self) { _ = try await call(handlers, "web-diag", batch(1)) }
        await #expect(throws: DaemonRPCError.self) { _ = try await call(handlers, "list-web-diag") }
    }
}
