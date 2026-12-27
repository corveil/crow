import Foundation
import Testing
import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
@testable import CrowDaemon

/// crow#1819: `list-sessions` carries `inbox_at` on every row, whatever the
/// session's kind or runtime, and `flags` with each global trial flag's
/// state, which the web UI gates its trial surfaces on.
@Suite struct ListSessionsInboxTests {
    @MainActor
    private func router(_ appState: AppState, devRoot: String) -> CommandRouter {
        makeCommandRouter(
            appState: appState,
            store: JSONStore.temporary(),
            git: GitManager(),
            devRoot: devRoot,
            cockpit: nil)
    }

    private func tempDevRoot() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-inbox-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        return dir.path
    }

    private func listSessions(_ router: CommandRouter) async throws -> [String: JSONValue] {
        let response = await router.handle(request: JSONRPCRequest(id: 1, method: "list-sessions"))
        #expect(response.error == nil)
        return try #require(response.result)
    }

    private func rows(_ result: [String: JSONValue]) -> [String: [String: JSONValue]] {
        var out: [String: [String: JSONValue]] = [:]
        for row in result["sessions"]?.arrayValue ?? [] {
            if let object = row.objectValue, let id = object["id"]?.stringValue { out[id] = object }
        }
        return out
    }

    @Test @MainActor func everyRowCarriesInboxAt() async throws {
        let created = Date(timeIntervalSince1970: 1_797_000_000)
        let appState = AppState()
        let work = Session(name: "work", kind: .work, createdAt: created)
        let sdk = Session(name: "sdk", kind: .work, agentRuntime: .sdk, createdAt: created)
        let review = Session(name: "review", kind: .review, createdAt: created)
        let job = Session(name: "job", kind: .job, createdAt: created)
        let manager = Session(name: "manager", kind: .manager, createdAt: created)
        appState.sessions = [work, sdk, review, job, manager]

        // A terminal session whose turn ended, and an SDK session whose run did.
        appState.hookState(for: work.id).lastTopLevelStopAt = created.addingTimeInterval(60)
        appState.hookState(for: sdk.id).runtimeStatus = RuntimeSessionStatus(
            runner: .live, activity: .done, agentState: .idle,
            latestRunCompletedAt: "2026-12-11T14:42:00.500Z")

        let listed = rows(try await listSessions(router(appState, devRoot: try tempDevRoot())))
        #expect(listed.count == 5)
        for (id, row) in listed {
            #expect(row["inbox_at"]?.stringValue != nil, "\(row["name"]?.stringValue ?? id) has no inbox_at")
        }
        #expect(listed[work.id.uuidString]?["inbox_at"] == .string("2026-12-11T14:41:00.000Z"))
        #expect(listed[sdk.id.uuidString]?["inbox_at"] == .string("2026-12-11T14:42:00.500Z"))
        #expect(listed[job.id.uuidString]?["inbox_at"] == .string("2026-12-11T14:40:00.000Z"))
    }

    /// crow#1987: every row says what it needs the operator for, and which of
    /// the four sections that puts it in.
    @Test @MainActor func everyRowCarriesNeedsYouAndState() async throws {
        let appState = AppState()
        let asking = Session(name: "asking")
        let idle = Session(name: "idle")
        var later = Session(name: "later")
        later.snoozedUntil = SessionSnooze.indefiniteUntil
        let done = Session(name: "done", status: .completed)
        appState.sessions = [asking, idle, later, done]
        appState.hookState(for: asking.id).pendingNotification = HookNotification(
            message: "Which one?", notificationType: "question")
        let listed = rows(try await listSessions(router(appState, devRoot: try tempDevRoot())))
        for (session, state) in [(asking, "needs_you"), (idle, "working"), (later, "later"), (done, "done")] {
            #expect(listed[session.id.uuidString]?["state"] == .string(state), "\(session.name)")
        }
        let need = listed[asking.id.uuidString]?["needs_you"]?.arrayValue?.first?.objectValue
        #expect(need?["kind"] == .string("question"))
        #expect(need?["message"]?.stringValue?.isEmpty == false && need?["since"]?.stringValue != nil)
        #expect(listed[idle.id.uuidString]?["needs_you"] == .array([]))
    }

    @Test @MainActor func flagsSayWhetherAGlobalTrialIsOn() async throws {
        let devRoot = try tempDevRoot()
        let appState = AppState()
        appState.sessions = [Session(name: "work")]
        let router = router(appState, devRoot: devRoot)

        // No config: off.
        var result = try await listSessions(router)
        #expect(result["flags"]?.objectValue?["ci.fullChip"] == .bool(false))

        var config = AppConfig()
        try ExperimentFlags.startTrial(.ciFullChip, now: Date(), in: &config)
        try ConfigStore.saveConfig(config, devRoot: devRoot)
        result = try await listSessions(router)
        #expect(result["flags"]?.objectValue?["ci.fullChip"] == .bool(true))

        try ExperimentFlags.recordVerdict(.kill, on: .ciFullChip, by: "test", note: nil, now: Date(), in: &config)
        try ConfigStore.saveConfig(config, devRoot: devRoot)
        result = try await listSessions(router)
        #expect(result["flags"]?.objectValue?["ci.fullChip"] == .bool(false), "a killed flag is off")
        #expect(result["flags"]?.objectValue?.keys.contains { $0.hasPrefix("threads.") } == false,
                "the kept trials are flags no more (crow#1986)")
    }

    @Test func onlyGlobalFlagsAreListed() {
        var config = AppConfig()
        let specs = ExperimentRegistry.testSpecs
        #expect(globalFlagsJSON(config, specs: specs) == .object(["sample.globalTrial": .bool(false)]))
        try? ExperimentFlags.startTrial(ExperimentRegistry.testGlobalSample, now: Date(), in: &config)
        #expect(globalFlagsJSON(config, specs: specs) == .object(["sample.globalTrial": .bool(true)]))
        #expect(globalFlagsJSON(nil, specs: specs) == .object(["sample.globalTrial": .bool(false)]))
    }
}
