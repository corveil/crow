import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// `inbox-dismiss`, and what `list-sessions` leaves out after it.
@Suite("Inbox dismiss RPC")
struct InboxRPCHandlerTests {
    @Test @MainActor func aDismissedJobLeavesListSessions() async throws {
        let devRoot = FileManager.default.temporaryDirectory.appendingPathComponent("crow-inbox-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: devRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        var config = AppConfig()
        config.jobs = ["one", "two"].map { name in
            JobConfig(
                name: name, workspace: "", repo: "", prompts: ["p"], schedule: .interval(seconds: 60),
                target: .manager(sessionID: UUID()),
                runs: [60.0, 120.0].map { JobRunRecord(at: Date(timeIntervalSinceNow: -$0), outcome: .failed) })
        }
        try ConfigStore.saveConfig(config, devRoot: devRoot)
        let router = makeCommandRouter(
            appState: AppState(), store: JSONStore.temporary(), git: GitManager(), devRoot: devRoot, cockpit: nil)
        func call(_ method: String, _ params: [String: JSONValue] = [:]) async -> JSONRPCResponse {
            await router.handle(request: JSONRPCRequest(id: 1, method: method, params: params))
        }
        func failing() async -> [JSONValue?] {
            let rows = await call("list-sessions").result?["failing_jobs"]?.arrayValue ?? []
            return rows.map { $0.objectValue?["name"] }
        }
        #expect(await failing() == [.string("one"), .string("two")])

        let id = config.jobs[0].id.uuidString
        let done = await call("inbox-dismiss", ["kind": .string("failing_job"), "id": .string(id.lowercased())])
        #expect(done.result?["dismissed"] == .bool(true))
        #expect(await failing() == [.string("two")])

        let none = await call("inbox-dismiss", ["kind": .string("merge_alert"), "id": .string("acme/api")])
        #expect(none.result?["dismissed"] == .bool(false), "no such card")
        #expect(await call("inbox-dismiss", ["kind": .string("session"), "id": .string(id)]).error != nil)
        #expect(await call("inbox-dismiss", ["kind": .string("release")]).error != nil)
    }
}
