import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon
@testable import CrowEngine

/// What crowd does around ``ReleaseSchedule`` (crow#2021): which workspace a
/// session gets, how it is doing, and the older skill's jobs.
@Suite("ReleaseSchedule in crowd (crow#2021)")
@MainActor
struct ReleaseScheduleHostTests {
    let devRoot = FileManager.default.temporaryDirectory.appendingPathComponent("release-host-\(UUID().uuidString)").path
    let appState = AppState()
    let acme = WorkspaceInfo(name: "Acme"), other = WorkspaceInfo(name: "Other")

    private func host(clone: String? = nil, aws: UUID? = nil) -> ReleaseScheduleHost {
        ReleaseScheduleHost(devRoot: devRoot, appState: appState, sessionService: nil, waitsForAWS: { $0 == aws }, clone: { _ in clone })
    }

    private func record(session: UUID? = nil) throws -> ReleaseRecord {
        ReleaseRecord(
            id: try ReleaseID("acme/api@v1"), commit: "a", createdAt: Date(), since: "v0", sinceCommit: "b", changes: [],
            session: session?.uuidString)
    }

    private func save(_ change: (inout AppConfig) -> Void = { _ in }) throws {
        try FileManager.default.createDirectory(atPath: devRoot + "/.claude", withIntermediateDirectories: true)
        var config = AppConfig()
        config.workspaces = [acme, other]
        change(&config)
        try ConfigStore.saveConfig(config, devRoot: devRoot)
    }

    @Test func theWorkspaceIsTheSessionsThenTheClonesThenTheDefault() async throws {
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try save()
        let session = Session(name: "Release", kind: .manager, workspaceID: other.id)
        appState.sessions = [session]
        #expect(try await host(clone: devRoot + "/Acme/api").io.workspace(record(session: session.id)) == other.id)
        #expect(try await host(clone: devRoot + "/Acme/api").io.workspace(record(session: UUID())) == acme.id)
        await #expect(throws: ReleaseError.self) { _ = try await host().io.workspace(record()) }
        try save { $0.defaults.managerWorkspace = "Other" }
        #expect(try await host().io.workspace(record()) == other.id)
    }

    @Test func aSessionThatIsOverOrNeverWasIsGone() async throws {
        let live = Session(name: "a", kind: .manager), archived = Session(name: "b", status: .archived, kind: .manager)
        let completed = Session(name: "c", status: .completed, kind: .manager)
        appState.sessions = [live, archived, completed]
        let io = host().io
        for id in [UUID(), archived.id, completed.id] { #expect(await io.state(id) == .gone) }
        #expect(await io.state(live.id) == .idle)
        #expect(await host(aws: live.id).io.state(live.id) == .aws)
        #expect(await host(aws: archived.id).io.state(archived.id) == .gone)
    }

    @Test func withoutTmuxItSaysWhyNothingStarts() async throws {
        let start = ReleaseSchedule.Start(session: UUID(), workspace: acme.id, parent: nil, name: "x", prompt: "x", releases: [])
        let error = await #expect(throws: ReleaseError.self) { try await host().io.start(start) }
        #expect(error?.description.contains("tmux") == true)
    }

    @Test func aJobWithNothingLeftIsRemovedAndTheOthersStay() throws {
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        func job(_ name: String, _ prompt: String) -> JobConfig {
            JobConfig(name: name, workspace: "Acme", repo: "", prompts: [prompt], schedule: .interval(seconds: 86400), target: .newManager)
        }
        try save {
            $0.jobs = [
                job("api-v1 ops re-checks", "/crow-release-test api-v1 ops"), job("api-v2 ops re-checks", "/crow-release api-v2 ops"),
                job("Nightly", "Look at it"),
            ]
        }
        try FileManager.default.createDirectory(atPath: devRoot + "/.claude/release/api-v2", withIntermediateDirectories: true)
        let releases = ReleaseRPC(
            store: ReleaseStore(directory: URL(fileURLWithPath: devRoot + "/releases")),
            planner: ReleasePlanner(io: .init(clone: { _ in nil }, git: { _, _ in "" }, gh: { _ in "" })))
        for _ in 0..<2 { removeOldReleaseJobs(devRoot: devRoot, releases: releases) }
        #expect(ConfigStore.loadConfig(devRoot: devRoot)?.jobs.map(\.name) == ["api-v2 ops re-checks", "Nightly"])
    }
}
