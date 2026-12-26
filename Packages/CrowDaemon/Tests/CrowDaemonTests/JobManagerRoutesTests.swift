import Foundation
import Testing
import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
@testable import CrowDaemon

/// `job-add` / `job-edit` with a `manager` param (CROW-1606), end to end:
/// request in through the real router, `config.json` out on disk.
@Suite struct JobManagerRoutesTests {
    private let workspace = WorkspaceInfo(name: "Corveil")

    private func tempDevRoot() throws -> String {
        let dir = NSTemporaryDirectory() + "crow-1606-job-routes-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try ConfigStore.saveConfig(AppConfig(workspaces: [workspace]), devRoot: dir)
        return dir
    }

    @MainActor
    private func router(devRoot: String, managers: [Session]) -> CommandRouter {
        let appState = AppState()
        appState.sessions = managers
        return makeCommandRouter(
            appState: appState, store: JSONStore.temporary(), git: GitManager(),
            devRoot: devRoot, cockpit: nil, soundLibrary: .temporary())
    }

    private func add(_ router: CommandRouter, _ extra: [String: JSONValue]) async -> JSONRPCResponse {
        var params: [String: JSONValue] = [
            "name": .string("brief check"),
            "prompts": .array([.string("/crow-backlog-brief crow check")]),
            "schedule": .object(["type": .string("interval"), "seconds": .int(300)]),
        ]
        params.merge(extra) { _, new in new }
        return await router.handle(request: JSONRPCRequest(id: 1, method: "job-add", params: params))
    }

    private func storedJobs(_ devRoot: String) -> [JobConfig] {
        ConfigStore.loadConfig(devRoot: devRoot)?.jobs ?? []
    }

    @Test func addingAJobForAManagerSessionStoresNoRepo() async throws {
        let devRoot = try tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let manager = Session(name: "brief", kind: .manager)
        let router = await router(devRoot: devRoot, managers: [manager])

        let resp = await add(router, ["manager": .string(manager.id.uuidString)])

        #expect(resp.error == nil)
        let job = try #require(resp.result?["job"]?.objectValue)
        #expect(job["target"] == .string("manager"))
        #expect(job["manager_session_id"] == .string(manager.id.uuidString))
        #expect(job["repo"] == nil)
        let stored = try #require(storedJobs(devRoot).first)
        #expect(stored.target == .manager(sessionID: manager.id))
        #expect(stored.repo == "")
    }

    @Test func addingAJobForAWorkspaceOpensAFreshManagerEachRun() async throws {
        let devRoot = try tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let router = await router(devRoot: devRoot, managers: [])

        let resp = await add(router, ["manager": .string("corveil")])

        #expect(resp.error == nil)
        let stored = try #require(storedJobs(devRoot).first)
        #expect(stored.target == .newManager)
        #expect(stored.workspace == "Corveil")
    }

    /// A work session's id is not a Manager, and `manager` can't be mixed
    /// with a repo.
    @Test func badManagerJobsAreRejected() async throws {
        let devRoot = try tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let work = Session(name: "w", kind: .work)
        let router = await router(devRoot: devRoot, managers: [work])

        let notAManager = await add(router, ["manager": .string(work.id.uuidString)])
        let mixed = await add(router, [
            "manager": .string("Corveil"), "workspace": .string("Corveil"), "repo": .string("corveil/crow"),
        ])
        let neither = await add(router, [:])

        #expect(notAManager.error != nil)
        #expect(mixed.error != nil)
        #expect(neither.error != nil)
        #expect(storedJobs(devRoot).isEmpty)
    }

    @Test func repoJobsAreAddedAsBefore() async throws {
        let devRoot = try tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let router = await router(devRoot: devRoot, managers: [])

        let resp = await add(router, ["workspace": .string("Corveil"), "repo": .string("corveil/crow")])

        #expect(resp.error == nil)
        let stored = try #require(storedJobs(devRoot).first)
        #expect(stored.target == .repo)
        #expect(stored.repo == "corveil/crow")
        #expect(stored.workspace == "Corveil")
    }

    @Test func editMovesAJobBetweenARepoAndAManager() async throws {
        let devRoot = try tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let manager = Session(name: "brief", kind: .manager)
        let router = await router(devRoot: devRoot, managers: [manager])
        let added = await add(router, ["workspace": .string("Corveil"), "repo": .string("corveil/crow")])
        let id = try #require(added.result?["job"]?.objectValue?["id"])

        let toManager = await router.handle(request: JSONRPCRequest(id: 2, method: "job-edit", params: [
            "job_id": id, "manager": .string(manager.id.uuidString),
        ]))
        #expect(toManager.error == nil)
        #expect(storedJobs(devRoot).first?.target == .manager(sessionID: manager.id))
        #expect(storedJobs(devRoot).first?.repo == "")

        // A Manager session has its own workspace: a bare workspace edit is refused.
        let workspaceOnly = await router.handle(request: JSONRPCRequest(id: 3, method: "job-edit", params: [
            "job_id": id, "workspace": .string("Corveil"),
        ]))
        #expect(workspaceOnly.error != nil)

        // With no workspace left, going back to a repo needs one.
        let repoOnly = await router.handle(request: JSONRPCRequest(id: 4, method: "job-edit", params: [
            "job_id": id, "repo": .string("corveil/crow"),
        ]))
        #expect(repoOnly.error != nil)
        let back = await router.handle(request: JSONRPCRequest(id: 5, method: "job-edit", params: [
            "job_id": id, "repo": .string("corveil/crow"), "workspace": .string("Corveil"),
        ]))
        #expect(back.error == nil)
        let stored = try #require(storedJobs(devRoot).first)
        #expect(stored.target == .repo)
        #expect(stored.repo == "corveil/crow")
        #expect(stored.workspace == "Corveil")
    }

    /// The web Settings modal re-sends every job it loaded. Saving one opened
    /// before a run must not roll back the run history or `lastRunAt`.
    @Test func aStaleSettingsSaveKeepsTheRunHistory() async throws {
        let devRoot = try tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let manager = UUID()
        var job = JobConfig(
            name: "brief", workspace: "", repo: "", prompts: ["go"],
            schedule: .interval(seconds: 300), target: .manager(sessionID: manager))
        let loaded = AppConfig(workspaces: [workspace], jobs: [job])
        job.recordRun(JobRunRecord(at: Date(timeIntervalSince1970: 1_765_206_000), outcome: .sent,
                                   sessionID: manager), advancesSchedule: true)
        try ConfigStore.saveConfig(AppConfig(workspaces: [workspace], jobs: [job]), devRoot: devRoot)
        var edited = loaded
        edited.jobs[0].name = "brief (renamed)"
        let router = await router(devRoot: devRoot, managers: [])

        let resp = await router.handle(request: JSONRPCRequest(id: 1, method: "set-config", params: [
            "config": .string(String(decoding: try JSONEncoder().encode(edited), as: UTF8.self)),
        ]))

        #expect(resp.error == nil)
        let stored = try #require(storedJobs(devRoot).first)
        #expect(stored.name == "brief (renamed)")
        #expect(stored.runs == job.runs)
        #expect(stored.lastRunAt == job.lastRunAt)
        #expect(stored.target == .manager(sessionID: manager))
    }

    /// Nor may it point a job back at a Manager the scheduler replaced while
    /// the modal was open (crow#1980).
    @Test func aStaleSettingsSaveKeepsAReplacedManager() async throws {
        let devRoot = try tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let (gone, new) = (UUID(), Session(name: "brief", kind: .manager))
        var job = JobConfig(
            name: "brief", workspace: "", repo: "", prompts: ["go"],
            schedule: .interval(seconds: 300), target: .manager(sessionID: gone))
        var edited = AppConfig(workspaces: [workspace], jobs: [job])
        edited.jobs[0].name = "brief (renamed)"
        job.target = .manager(sessionID: new.id)
        job.workspace = workspace.name
        try ConfigStore.saveConfig(AppConfig(workspaces: [workspace], jobs: [job]), devRoot: devRoot)
        let router = await router(devRoot: devRoot, managers: [new])

        let resp = await router.handle(request: JSONRPCRequest(id: 1, method: "set-config", params: [
            "config": .string(String(decoding: try JSONEncoder().encode(edited), as: UTF8.self)),
        ]))

        #expect(resp.error == nil)
        let stored = try #require(storedJobs(devRoot).first)
        #expect(stored.name == "brief (renamed)")
        #expect(stored.target == .manager(sessionID: new.id))
        #expect(stored.workspace == workspace.name)
    }
}
