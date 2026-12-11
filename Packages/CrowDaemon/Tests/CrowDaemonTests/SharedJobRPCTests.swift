import Foundation
import Testing
import CrowCore
import CrowEngine
import CrowGit
import CrowIPC
import CrowPersistence
@testable import CrowDaemon

/// CROW-1607 / ADR 0036: the `job-*` verbs over shared jobs. The shared repo is
/// an in-memory store; the git store's own races are in CrowEngine's tests.
@Suite struct SharedJobRPCTests {
    private struct Fixture {
        let devRoot: String
        let store: InMemorySharedJobStore
        let service: SharedJobsService
        let router: CommandRouter
        let appState: AppState
    }

    private static let local = JobConfig(
        name: "local-audit", workspace: "Corveil", repo: "corveil/crow", prompts: ["audit"],
        schedule: .interval(seconds: 3600), lastRunAt: Date(timeIntervalSince1970: 1_765_000_000))

    @MainActor
    private func fixture(sharedRepo: Bool = true, shared: [JobConfig] = []) throws -> Fixture {
        let devRoot = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crowd-shared-jobs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: devRoot, withIntermediateDirectories: true)
        try ConfigStore.saveConfig(AppConfig(
            workspaces: [WorkspaceInfo(name: "Corveil")],
            jobs: [Self.local],
            sharedJobs: sharedRepo ? SharedJobsSettings(workspace: "Corveil", repo: "corveil/crow") : nil
        ), devRoot: devRoot)
        let store = InMemorySharedJobStore(definitions: shared)
        let service = SharedJobsService(
            devRoot: devRoot,
            settingsProvider: { ConfigStore.loadConfig(devRoot: devRoot)?.sharedJobs },
            storeFactory: { _, _ in store.handle(machine: "machine-a", operatorName: "Dana") })
        let appState = AppState()
        let router = makeCommandRouter(
            appState: appState, store: JSONStore.temporary(), git: GitManager(),
            devRoot: devRoot, cockpit: nil, sharedJobs: service)
        return Fixture(devRoot: devRoot, store: store, service: service, router: router, appState: appState)
    }

    @MainActor
    private func call(_ f: Fixture, _ method: String, _ params: [String: JSONValue] = [:]) async -> JSONRPCResponse {
        await f.router.handle(request: JSONRPCRequest(id: 1, method: method, params: params))
    }

    private func jobs(_ response: JSONRPCResponse) throws -> [[String: JSONValue]] {
        try #require(response.result?["jobs"]?.arrayValue).compactMap(\.objectValue)
    }

    private func localJobs(_ f: Fixture) -> [JobConfig] {
        ConfigStore.loadConfig(devRoot: f.devRoot)?.jobs ?? []
    }

    private let addParams: [String: JSONValue] = [
        "name": .string("daily-brief"),
        "workspace": .string("Corveil"),
        "repo": .string("corveil/crow"),
        "prompts": .array([.string("/crow-backlog-brief check")]),
        "schedule": .object(["type": .string("dailyAt"), "hour": .int(9), "minute": .int(0), "weekdays": .array([])]),
        "shared": .bool(true),
        "time_zone": .string("America/New_York"),
    ]

    @Test @MainActor func withNoSharedRepoTheListIsExactlyTheLocalJobs() async throws {
        let f = try fixture(sharedRepo: false, shared: [JobConfig(
            name: "elsewhere", workspace: "Corveil", repo: "o/r", prompts: ["x"],
            schedule: .interval(seconds: 60), shared: true, timeZone: "UTC")])
        await f.service.refresh()
        let list = try jobs(await call(f, "job-list"))
        #expect(list.count == 1)
        #expect(list.first?["name"] == .string("local-audit"))
        #expect(list.first?["shared"] == .bool(false))
    }

    @Test @MainActor func addSharedPublishesAndNeverTouchesConfig() async throws {
        let f = try fixture()
        let resp = await call(f, "job-add", addParams)
        #expect(resp.error == nil, "\(String(describing: resp.error))")
        let job = try #require(resp.result?["job"]?.objectValue)
        #expect(job["shared"] == .bool(true))
        #expect(job["time_zone"] == .string("America/New_York"))
        #expect(localJobs(f).map(\.name) == ["local-audit"])

        let list = try jobs(await call(f, "job-list"))
        #expect(list.map { $0["name"] } == [.string("local-audit"), .string("daily-brief")])
    }

    @Test @MainActor func addSharedWithoutARepoSaysHowToSetOneUp() async throws {
        let f = try fixture(sharedRepo: false)
        let resp = await call(f, "job-add", addParams)
        #expect(resp.error?.message.contains("job shared-repo set") == true)
        #expect(f.service.definitions.isEmpty)
    }

    @Test @MainActor func namesAreUniqueAcrossLocalAndShared() async throws {
        let f = try fixture()
        var params = addParams
        params["name"] = .string("local-audit")
        let resp = await call(f, "job-add", params)
        #expect(resp.error?.code == RPCErrorCode.invalidParams)
    }

    /// A job that targets an existing Manager (CROW-1606) runs in one
    /// machine's Manager, and a shared job runs on whichever machine claims
    /// its period, so the two never meet: not on add, not by sharing a local
    /// Manager job, not by retargeting a shared job. Each is refused with the
    /// same message, and nothing is published or moved (#1709 keeps this).
    @Test @MainActor func anExistingManagerJobIsNeverShared() async throws {
        let f = try fixture()
        let manager = Session(name: "brief", status: .active, kind: .manager)
        f.appState.sessions.append(manager)
        var params = addParams
        params["workspace"] = nil
        params["repo"] = nil
        params["manager"] = .string(manager.id.uuidString)
        let added = await call(f, "job-add", params)
        #expect(added.error?.code == RPCErrorCode.invalidParams)
        #expect(added.error?.message == sharedManagerJobRefusal)
        #expect(f.service.definitions.isEmpty)

        let managerJob = JobConfig(
            name: "loop", workspace: "", repo: "", prompts: ["/crow-backlog-brief check"],
            schedule: .interval(seconds: 3600), target: .manager(sessionID: manager.id))
        var config = try #require(ConfigStore.loadConfig(devRoot: f.devRoot))
        config.jobs.append(managerJob)
        try ConfigStore.saveConfig(config, devRoot: f.devRoot)
        let shared = await call(f, "job-share", ["job_id": .string(managerJob.id.uuidString)])
        #expect(shared.error?.code == RPCErrorCode.invalidParams)
        #expect(shared.error?.message == sharedManagerJobRefusal)
        #expect(localJobs(f).contains { $0.id == managerJob.id })
        #expect(f.service.definitions.isEmpty)

        let repoJob = try #require(await call(f, "job-add", addParams).result?["job"]?.objectValue)
        let id = try #require(repoJob["id"])
        let edit = await call(f, "job-edit", ["job_id": id, "manager": .string(manager.id.uuidString)])
        #expect(edit.error?.code == RPCErrorCode.invalidParams)
        #expect(edit.error?.message == sharedManagerJobRefusal)
        #expect(f.service.definitions.map(\.target) == [.repo])
    }

    /// #1709: a job that opens a fresh Manager each run can be shared: any
    /// machine can open one. On add, by sharing a local one, and by
    /// retargeting a shared repo job.
    @Test @MainActor func aFreshManagerJobCanBeShared() async throws {
        let f = try fixture()
        var params = addParams
        params["name"] = .string("Backlog brief (crow)")
        params["workspace"] = nil
        params["repo"] = nil
        params["manager"] = .string("corveil")
        let added = await call(f, "job-add", params)
        #expect(added.error == nil, "\(String(describing: added.error))")
        let job = try #require(added.result?["job"]?.objectValue)
        #expect(job["shared"] == .bool(true))
        #expect(job["target"] == .string("newManager"))
        #expect(job["workspace"] == .string("Corveil"))
        #expect(job["repo"] == nil)
        #expect(localJobs(f).map(\.name) == ["local-audit"])

        let local = JobConfig(
            name: "loop", workspace: "Corveil", repo: "", prompts: ["/flag-audit"],
            schedule: .interval(seconds: 86_400), target: .newManager)
        var config = try #require(ConfigStore.loadConfig(devRoot: f.devRoot))
        config.jobs.append(local)
        try ConfigStore.saveConfig(config, devRoot: f.devRoot)
        let shared = await call(f, "job-share", ["job_id": .string(local.id.uuidString)])
        #expect(shared.error == nil, "\(String(describing: shared.error))")
        #expect(!localJobs(f).contains { $0.id == local.id })

        let repoJob = try #require(await call(f, "job-add", addParams).result?["job"]?.objectValue)
        let id = try #require(repoJob["id"])
        let edit = await call(f, "job-edit", ["job_id": id, "manager": .string("Corveil")])
        #expect(edit.error == nil, "\(String(describing: edit.error))")
        #expect(edit.result?["job"]?.objectValue?["target"] == .string("newManager"))
        #expect(Set(f.service.definitions.map(\.target)) == [.newManager])
        #expect(f.service.definitions.allSatisfy { $0.repo.isEmpty && $0.workspace == "Corveil" })
    }

    @Test @MainActor func editEnableDeleteGoToTheSharedRepo() async throws {
        let f = try fixture()
        let added = try #require(await call(f, "job-add", addParams).result?["job"]?.objectValue)
        let id = try #require(added["id"])

        let edited = await call(f, "job-edit", ["job_id": id, "name": .string("brief-v2")])
        #expect(edited.result?["job"]?.objectValue?["name"] == .string("brief-v2"))
        let disabled = await call(f, "job-disable", ["job_id": id])
        #expect(disabled.result?["job"]?.objectValue?["enabled"] == .bool(false))
        let fetched = try await f.store.handle(machine: "machine-b").load().definitions
        #expect(fetched.map(\.name) == ["brief-v2"])
        #expect(fetched.first?.enabled == false)

        let copy = await call(f, "job-duplicate", ["job_id": id])
        #expect(copy.result?["job"]?.objectValue?["shared"] == .bool(true))

        _ = await call(f, "job-delete", ["job_id": id])
        let remaining = try await f.store.handle(machine: "machine-b").load().definitions
        #expect(remaining.map(\.name) == ["brief-v2 copy"])
        #expect(localJobs(f).map(\.name) == ["local-audit"])
    }

    @Test @MainActor func shareMovesALocalJobInAndUnshareMovesItBack() async throws {
        let f = try fixture()
        let id = JSONValue.string(Self.local.id.uuidString)
        let shared = await call(f, "job-share", ["job_id": id, "time_zone": .string("UTC")])
        #expect(shared.error == nil, "\(String(describing: shared.error))")
        #expect(shared.result?["job"]?.objectValue?["shared"] == .bool(true))
        #expect(localJobs(f).isEmpty)
        #expect(f.service.definitions.map(\.id) == [Self.local.id])

        let again = await call(f, "job-share", ["job_id": id])
        #expect(again.error != nil)

        let unshared = await call(f, "job-unshare", ["job_id": id])
        #expect(unshared.error == nil, "\(String(describing: unshared.error))")
        #expect(f.service.definitions.isEmpty)
        let back = try #require(localJobs(f).first)
        #expect(back.id == Self.local.id)
        #expect(back.shared == false)
        #expect(back.timeZone == "UTC")
    }

    /// Review G1 (PR #1610): sharing used to publish, then claim the period the
    /// job had already run in, leaving a window for a tick to run it again.
    /// Periods now count from the share, so there is no period to run.
    @Test @MainActor func sharingNeverFiresTheJobOnTheSpot() async throws {
        let f = try fixture()
        // An hourly job created three hours ago that ran ten minutes ago.
        var job = Self.local
        job.createdAt = Date().addingTimeInterval(-3 * 3600 - 1200)
        job.lastRunAt = Date().addingTimeInterval(-600)
        try ConfigStore.saveConfig(AppConfig(
            workspaces: [WorkspaceInfo(name: "Corveil")], jobs: [job],
            sharedJobs: SharedJobsSettings(workspace: "Corveil", repo: "corveil/crow")
        ), devRoot: f.devRoot)
        _ = await call(f, "job-share", ["job_id": .string(job.id.uuidString)])
        let stored = try #require(f.service.definition(id: job.id))
        #expect(SharedJobPeriod.current(for: stored, at: Date()) == nil)
        #expect(SharedJobPeriod.current(for: stored, at: Date().addingTimeInterval(3601)) != nil)
        #expect(await f.store.claimCount == 0)
        let listed = try #require(jobs(await call(f, "job-list")).first)
        #expect(listed["edited_by"] == .string("Dana"))
        #expect(listed["edited_on"] == .string("machine-a"))
    }

    /// Review Y2/Y3 (PR #1610): an edit names its editor, and only a schedule
    /// edit moves where periods count from.
    @Test @MainActor func editsRecordTheEditorAndScheduleEditsRestartPeriods() async throws {
        let f = try fixture()
        let added = try #require(await call(f, "job-add", addParams).result?["job"]?.objectValue)
        let id = try #require(added["id"])
        let from = try #require(added["periods_from"])
        #expect(added["edited_by"] == .string("Dana"))

        try await Task.sleep(nanoseconds: 1_100_000_000)
        let renamed = try #require(await call(f, "job-edit", ["job_id": id, "name": .string("renamed")])
            .result?["job"]?.objectValue)
        #expect(renamed["periods_from"] == from)
        let rescheduled = try #require(await call(f, "job-edit", [
            "job_id": id,
            "schedule": .object(["type": .string("interval"), "seconds": .int(7200)]),
        ]).result?["job"]?.objectValue)
        #expect(rescheduled["periods_from"] != from)
        #expect(rescheduled["edited_by"] == .string("Dana"))
    }

    @Test @MainActor func sharedRepoSetValidatesAndClearStopsListing() async throws {
        let f = try fixture(sharedRepo: false, shared: [JobConfig(
            name: "team", workspace: "Corveil", repo: "o/r", prompts: ["x"],
            schedule: .interval(seconds: 60), shared: true, timeZone: "UTC")])

        let bad = await call(f, "job-shared-repo-set", ["workspace": .string("Nope"), "repo": .string("o/r")])
        #expect(bad.error?.code == RPCErrorCode.invalidParams)

        let set = await call(f, "job-shared-repo-set", ["workspace": .string("Corveil"), "repo": .string("corveil/crow")])
        #expect(set.result?["configured"] == .bool(true))
        #expect(try jobs(await call(f, "job-list")).count == 2)
        let got = await call(f, "job-shared-repo-get")
        #expect(got.result?["repo"] == .string("corveil/crow"))
        #expect(got.result?["jobs"] == .int(1))
        #expect(got.result?["remote_url"] == .null)
        try FileManager.default.createDirectory(
            atPath: (f.devRoot as NSString).appendingPathComponent("Corveil/crow/.git"), withIntermediateDirectories: true)
        let cloned = await call(f, "job-shared-repo-get")
        #expect(cloned.result?["remote_url"] == .string("memory"))

        let cleared = await call(f, "job-shared-repo-set", ["clear": .bool(true)])
        #expect(cleared.result?["configured"] == .bool(false))
        #expect(ConfigStore.loadConfig(devRoot: f.devRoot)?.sharedJobs == nil)
        #expect(try jobs(await call(f, "job-list")).count == 1)
    }
}
