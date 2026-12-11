import Foundation
import Testing
import CrowCore
import CrowPersistence
@testable import CrowEngine

// #1709: a shared job can open a fresh Manager. Its period is claimed once
// across machines, its state is restored from the shared store before the
// Manager opens, and saved back once the run has ended.

/// Parks the runner's sleeps until the test opens the gate, so a test can act
/// while a run is still under way. Open by default.
@MainActor
private final class Gate {
    var open = true
    private var parked: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !open else { await Task.yield(); return }
        await withCheckedContinuation { parked.append($0) }
    }

    func release() {
        open = true
        let waiting = parked
        parked = []
        for continuation in waiting { continuation.resume() }
    }
}

/// What a machine's fresh Managers saw when they opened.
@MainActor
private final class Opened {
    struct Manager {
        let machine: String
        let id: UUID
        let prompt: String
        /// The state directory's files when the Manager opened.
        let files: [String: Data]
        /// `CROW_JOB_STATE_DIR` as the Manager's terminals get it.
        let environment: [String: String]
    }
    var managers: [Manager] = []
    var ranLocally: [UUID] = []
    /// Stands in for the Manager's agent: what it writes into its state
    /// directory during the run.
    var writes: [String: Data] = [:]
}

private struct Machine {
    let scheduler: JobScheduler
    let shared: SharedJobsService
    let appState: AppState
    let devRoot: String

    func stateDir(_ sessionID: UUID) -> URL { JobStatePaths.dir(sessionID: sessionID, devRoot: devRoot) }
    func record(_ sessionID: UUID) -> URL { JobStatePaths.record(sessionID: sessionID, devRoot: devRoot) }
}

private func tempRoot(_ label: String) throws -> URL {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("crow-1709-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

/// A shared hourly job that opens a fresh Manager in workspace "W", whose
/// current period opened an hour ago.
private func sharedManagerJob(prompts: [String] = ["/crow-backlog-brief crow check"]) -> JobConfig {
    JobConfig(
        name: "Backlog brief", workspace: "W", repo: "", prompts: prompts,
        schedule: .interval(seconds: 3600), target: .newManager,
        createdAt: Date().addingTimeInterval(-2 * 3600 - 60),
        shared: true, timeZone: "UTC")
}

/// One machine with workspace "W" configured: its own AppState, scheduler and
/// state root, a shared jobs service over `store`, and a `createManager` stub
/// that records what the new Manager saw and plays its agent's writes.
@MainActor
private func machine(
    _ name: String, root: URL, opened: Opened, gate: Gate = Gate(),
    store: InMemorySharedJobStore
) throws -> Machine {
    let devRoot = root.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: devRoot, withIntermediateDirectories: true)
    try ConfigStore.saveConfig(AppConfig(workspaces: [WorkspaceInfo(name: "W")]), devRoot: devRoot.path)
    let appState = AppState()
    let sessions = SessionService(
        store: JSONStore(directory: devRoot.appendingPathComponent("store")), appState: appState)
    // Every Manager's agent is Claude Code at an empty prompt box: idle.
    let io = ManagerJobIO(
        paneCommands: {
            Dictionary(uniqueKeysWithValues: appState.terminals.values.flatMap { $0 }.map { ($0.id, "claude") })
        },
        send: { _, _ in },
        sleep: { _ in await gate.wait() },
        composer: { _ in .empty })
    let scheduler = JobScheduler(appState: appState, sessionService: sessions, managerIO: io)
    let shared = SharedJobsService(
        devRoot: devRoot.path,
        settingsProvider: { SharedJobsSettings(workspace: "W", repo: "o/r") },
        storeFactory: { _, _ in store.handle(machine: name) })
    scheduler.sharedJobs = shared
    scheduler.devRootProvider = { devRoot.path }
    scheduler.onJobRun = { id, _, _ in opened.ranLocally.append(id) }
    scheduler.managerJobs.briefWritten = { _ in true }
    scheduler.managerJobs.createManager = { managerName, cwd, prompt, _, sessionID in
        let directory = JobStatePaths.dir(sessionID: sessionID, devRoot: devRoot.path)
        let files = (try? JobStateFiles.read(directory: directory)) ?? [:]
        opened.managers.append(.init(
            machine: name, id: sessionID, prompt: prompt, files: files,
            environment: SessionSurfaceController.artifactsEnv(sessionID: sessionID, devRoot: devRoot.path)
                .filter { $0.key == JobStatePaths.environmentKey }))
        let session = Session(id: sessionID, name: managerName, status: .active, kind: .manager, agentKind: .claudeCode)
        appState.sessions.append(session)
        appState.terminals[sessionID] = [
            SessionTerminal(sessionID: sessionID, cwd: cwd, command: "claude", isManaged: false),
        ]
        for (path, data) in opened.writes {
            let url = directory.appendingPathComponent(path)
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url)
        }
        return sessionID
    }
    return Machine(scheduler: scheduler, shared: shared, appState: appState, devRoot: devRoot.path)
}

@MainActor
private func eventually(timeout: TimeInterval = 15, _ condition: @MainActor () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return await condition()
}

@MainActor
private func settle(_ seconds: Double = 0.3) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}

private func data(_ text: String) -> Data { Data(text.utf8) }

@Suite struct SharedManagerJobTests {
    @Test @MainActor func twoMachinesRacingOpenOneFreshManager() async throws {
        let root = try tempRoot("race")
        defer { try? FileManager.default.removeItem(at: root) }
        let job = sharedManagerJob()
        let store = InMemorySharedJobStore(definitions: [job])
        let opened = Opened()
        let a = try machine("machine-a", root: root, opened: opened, store: store)
        let b = try machine("machine-b", root: root, opened: opened, store: store)
        await a.shared.refresh()
        await b.shared.refresh()

        a.scheduler.tick()
        b.scheduler.tick()
        #expect(await eventually { opened.managers.count == 1 })
        await settle()
        for _ in 0..<3 {
            a.scheduler.tick()
            b.scheduler.tick()
            await settle(0.1)
        }

        #expect(opened.managers.count == 1)
        #expect(await store.claimCount == 1)
        let manager = try #require(opened.managers.first)
        let runner = manager.machine == "machine-a" ? a.scheduler.managerJobs : b.scheduler.managerJobs
        #expect(await eventually { !runner.holdsState(manager.id) })
        // The prompt rode the launch, as for a local fresh-Manager job.
        #expect(opened.managers.first?.prompt == ManagerJobRunner.freshManagerPrompt(job.prompts[0], jobName: job.name))
        // A shared run is its claim: nothing is recorded locally.
        #expect(opened.ranLocally.isEmpty)
    }

    @Test @MainActor func theStateIsRestoredBeforeTheManagerOpensAndSavedAfterTheRun() async throws {
        let root = try tempRoot("round-trip")
        defer { try? FileManager.default.removeItem(at: root) }
        let job = sharedManagerJob(prompts: ["/crow-backlog-brief crow check", "then publish"])
        let store = InMemorySharedJobStore(definitions: [job])
        let saved: [String: Data] = [
            "backlog-brief/crow/artifact-url": data("https://claude.ai/artifact/1\n"),
            "backlog-brief/crow/current-round": data("r1\n"),
            "backlog-brief/crow/rounds/r1/cards.json": data("[]"),
        ]
        await store.seedState(jobID: job.id, files: saved)
        let restoredVersion = try #require(await store.state(for: job.id)?.version)
        let opened = Opened()
        // The run's agent moves the brief on to round 2.
        opened.writes = [
            "backlog-brief/crow/current-round": data("r2\n"),
            "backlog-brief/crow/rounds/r2/cards.json": data("[{\"id\":1}]"),
        ]
        let gate = Gate()
        gate.open = false
        let a = try machine("machine-a", root: root, opened: opened, gate: gate, store: store)
        await a.shared.refresh()

        a.scheduler.tick()
        #expect(await eventually { opened.managers.count == 1 })
        let manager = try #require(opened.managers.first)

        // Restored before the Manager opened, into the directory its
        // terminals are pointed at.
        #expect(manager.files == saved)
        let directory = a.stateDir(manager.id)
        #expect(manager.environment == [JobStatePaths.environmentKey: directory.path])
        // In the Manager's own folder, its working directory, so a sandboxed
        // agent can write it.
        #expect(directory.deletingLastPathComponent().path
            == ManagerIdentity.directory(devRoot: a.devRoot, sessionID: manager.id))
        // Crow's record of the restore sits beside it until the save.
        let record = try JobStateRunRecord.load(from: a.record(manager.id))
        #expect(record.jobID == job.id)
        #expect(record.version == restoredVersion)
        // Nothing is saved while the run is still under way.
        #expect(await store.stateSaveCount == 1)
        #expect(a.scheduler.managerJobs.holdsState(manager.id))

        gate.release()
        #expect(await eventually { !a.scheduler.managerJobs.holdsState(manager.id) })
        #expect(!FileManager.default.fileExists(atPath: a.record(manager.id).path))

        let state = try #require(await store.state(for: job.id))
        #expect(state.version != restoredVersion)
        #expect(await store.stateSaveCount == 2)
        var expected = saved
        expected.merge(opened.writes) { _, new in new }
        #expect(state.files == expected)

        // The next run, on the other machine, starts from what this one saved.
        let b = try machine("machine-b", root: root, opened: opened, store: store)
        await b.shared.refresh()
        opened.writes = [:]
        let next = try await b.scheduler.runNowReporting(job.id)
        #expect(opened.managers.count == 2)
        #expect(opened.managers.last?.machine == "machine-b")
        #expect(opened.managers.last?.files == expected)
        #expect(await eventually { !b.scheduler.managerJobs.holdsState(next.sessionID) })
    }

    @Test @MainActor func aRunThatChangedNothingSavesNothing() async throws {
        let root = try tempRoot("unchanged")
        defer { try? FileManager.default.removeItem(at: root) }
        let job = sharedManagerJob()
        let store = InMemorySharedJobStore(definitions: [job])
        await store.seedState(jobID: job.id, files: ["a": data("1")])
        let opened = Opened()
        let a = try machine("machine-a", root: root, opened: opened, store: store)
        await a.shared.refresh()

        let launch = try await a.scheduler.runNowReporting(job.id)
        #expect(await eventually { !a.scheduler.managerJobs.holdsState(launch.sessionID) })

        #expect(await store.stateSaveCount == 1)
        #expect(await store.state(for: job.id)?.files == ["a": data("1")])
    }

    /// A job with no state yet gets an empty directory, and its first save
    /// creates the state.
    @Test @MainActor func aJobsFirstRunStartsEmptyAndCreatesItsState() async throws {
        let root = try tempRoot("first")
        defer { try? FileManager.default.removeItem(at: root) }
        let job = sharedManagerJob()
        let store = InMemorySharedJobStore(definitions: [job])
        let opened = Opened()
        opened.writes = ["backlog-brief/crow/artifact-url": data("https://claude.ai/artifact/2\n")]
        let a = try machine("machine-a", root: root, opened: opened, store: store)
        await a.shared.refresh()

        let launch = try await a.scheduler.runNowReporting(job.id)
        #expect(opened.managers.first?.files == [:])
        #expect(opened.managers.first?.environment.isEmpty == false)
        #expect(await eventually { !a.scheduler.managerJobs.holdsState(launch.sessionID) })

        #expect(await store.state(for: job.id)?.files == opened.writes)
    }

    /// Another run saved since this one restored: this run's save is dropped,
    /// and the newer state stays.
    @Test @MainActor func aRunThatLostTheRaceLeavesTheNewerState() async throws {
        let root = try tempRoot("conflict")
        defer { try? FileManager.default.removeItem(at: root) }
        let job = sharedManagerJob()
        let store = InMemorySharedJobStore(definitions: [job])
        await store.seedState(jobID: job.id, files: ["current-round": data("r1\n")])
        let opened = Opened()
        opened.writes = ["current-round": data("r2-from-a\n")]
        let gate = Gate()
        gate.open = false
        let a = try machine("machine-a", root: root, opened: opened, gate: gate, store: store)
        await a.shared.refresh()

        a.scheduler.tick()
        #expect(await eventually { opened.managers.count == 1 })
        let manager = try #require(opened.managers.first)
        let restored = try #require(await store.state(for: job.id)?.version)
        let newer: [String: Data] = ["current-round": data("r2-from-b\n")]
        _ = try await store.handle(machine: "machine-b").saveState(
            jobID: job.id, jobName: job.name, files: newer, expected: restored)

        gate.release()
        #expect(await eventually { !a.scheduler.managerJobs.holdsState(manager.id) })

        #expect(await store.state(for: job.id)?.files == newer)
        #expect(await store.stateSaveCount == 2)
    }

    /// A state that can't be restored opens no Manager: the loop would start
    /// without its page and round.
    @Test @MainActor func aRestoreThatFailsOpensNoManager() async throws {
        let root = try tempRoot("restore-fails")
        defer { try? FileManager.default.removeItem(at: root) }
        let job = sharedManagerJob()
        let store = InMemorySharedJobStore(definitions: [job])
        await store.seedState(jobID: job.id, files: ["a": data("1")])
        let opened = Opened()
        let a = try machine("machine-a", root: root, opened: opened, store: store)
        await a.shared.refresh()
        // A file where the Managers' folders go: the directory can't be made.
        try FileManager.default.createDirectory(
            atPath: (a.devRoot as NSString).appendingPathComponent(".crow"), withIntermediateDirectories: true)
        try data("not a directory").write(to: JobStatePaths.managersRoot(devRoot: a.devRoot))

        await #expect {
            _ = try await a.scheduler.runNowReporting(job.id)
        } throws: { error in
            guard case .stateUnavailable(let why) = error as? JobScheduler.RunNowError else { return false }
            return why.hasPrefix("The job's state couldn't be restored")
        }
        #expect(opened.managers.isEmpty)
        #expect(opened.ranLocally.isEmpty)

        // A scheduled run spends its period, and still opens nothing.
        a.scheduler.tick()
        #expect(await eventually { await store.claimCount == 1 })
        await settle()
        #expect(opened.managers.isEmpty)
        #expect(await store.stateSaveCount == 1)
    }

    /// A shared job's restore needs the shared store; an unreachable one fails
    /// the run the same way.
    @Test @MainActor func anUnreachableStoreOpensNoManager() async throws {
        let root = try tempRoot("unreachable")
        defer { try? FileManager.default.removeItem(at: root) }
        let job = sharedManagerJob()
        let store = InMemorySharedJobStore(definitions: [job])
        let opened = Opened()
        let a = try machine("machine-a", root: root, opened: opened, store: store)
        await a.shared.refresh()
        await store.setReachable(false)

        await #expect(throws: JobScheduler.RunNowError.self) {
            _ = try await a.scheduler.runNowReporting(job.id)
        }
        #expect(opened.managers.isEmpty)
    }

    /// A local fresh-Manager job keeps no state and gets no state directory.
    @Test @MainActor func aLocalFreshManagerJobHasNoState() async throws {
        let root = try tempRoot("local")
        defer { try? FileManager.default.removeItem(at: root) }
        var job = sharedManagerJob()
        job.shared = false
        let store = InMemorySharedJobStore()
        let opened = Opened()
        opened.writes = ["a": data("1")]
        let a = try machine("machine-a", root: root, opened: opened, store: store)
        a.scheduler.jobsProvider = { [job] }

        let launch = try await a.scheduler.runNowReporting(job.id)
        #expect(opened.managers.first?.environment.isEmpty == true)
        #expect(!a.scheduler.managerJobs.holdsState(launch.sessionID))
        #expect(await eventually { !a.scheduler.managerJobs.isClaimed(launch.sessionID) })
        #expect(await store.stateSaveCount == 0)
        #expect(opened.ranLocally == [job.id])
    }

    /// A new run clears out the state of Managers that are gone, and keeps
    /// that of live ones, a Manager's own folder, and a run still waiting to
    /// be resumed.
    @Test @MainActor func aNewRunPrunesTheStateOfGoneManagers() async throws {
        let root = try tempRoot("prune")
        defer { try? FileManager.default.removeItem(at: root) }
        let job = sharedManagerJob()
        let store = InMemorySharedJobStore(definitions: [job])
        let opened = Opened()
        let a = try machine("machine-a", root: root, opened: opened, store: store)
        await a.shared.refresh()
        let goneID = UUID()
        let gone = a.stateDir(goneID)
        let live = Session(name: "Manager 2", status: .active, kind: .manager, agentKind: .claudeCode)
        a.appState.sessions.append(live)
        let kept = a.stateDir(live.id)
        let unresumedID = UUID()
        let unresumed = a.stateDir(unresumedID)
        let other = JobStatePaths.managersRoot(devRoot: a.devRoot).appendingPathComponent("not-a-session/job-state")
        for dir in [gone, kept, unresumed, other] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try JobStateRunRecord(jobID: job.id, jobName: job.name, version: nil, restoredAt: Date())
            .write(to: a.record(unresumedID))

        let launch = try await a.scheduler.runNowReporting(job.id)
        #expect(await eventually { !a.scheduler.managerJobs.holdsState(launch.sessionID) })

        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: gone.path))
        #expect(fm.fileExists(atPath: gone.deletingLastPathComponent().path))
        #expect(fm.fileExists(atPath: kept.path))
        #expect(fm.fileExists(atPath: unresumed.path))
        #expect(fm.fileExists(atPath: other.path))
    }

    // MARK: - A restart in the middle of a run

    /// crowd stops while a run is under way. On the next start, the first
    /// tick picks the run up from its record and saves its state once the
    /// restored Manager's turn ends, over the version the run restored.
    @Test @MainActor func aRunCutOffByARestartIsSavedOnTheNextStart() async throws {
        let root = try tempRoot("restart")
        defer { try? FileManager.default.removeItem(at: root) }
        let job = sharedManagerJob()
        let store = InMemorySharedJobStore(definitions: [job])
        await store.seedState(jobID: job.id, files: ["current-round": data("r1\n")])
        let restored = try #require(await store.state(for: job.id)?.version)
        let opened = Opened()
        opened.writes = ["current-round": data("r2\n")]
        let gate = Gate()
        gate.open = false
        let before = try machine("machine-a", root: root, opened: opened, gate: gate, store: store)
        await before.shared.refresh()
        before.scheduler.tick()
        #expect(await eventually { opened.managers.count == 1 })
        let manager = try #require(opened.managers.first)
        #expect(FileManager.default.fileExists(atPath: before.record(manager.id).path))

        // The next crowd: a new scheduler over the same dev root, with the
        // Manager restored from the store. The old run's task never resumes.
        let after = try machine("machine-a", root: root, opened: opened, store: store)
        after.appState.sessions.append(
            Session(id: manager.id, name: "restored", status: .active, kind: .manager, agentKind: .claudeCode))
        after.appState.terminals[manager.id] = [
            SessionTerminal(sessionID: manager.id, cwd: after.devRoot, command: "claude", isManaged: false),
        ]
        // Its rebuilt pane still points at the state directory.
        let rebuilt = SessionSurfaceController.artifactsEnv(sessionID: manager.id, devRoot: after.devRoot)
        #expect(rebuilt[JobStatePaths.environmentKey] == after.stateDir(manager.id).path)
        after.scheduler.tick()
        #expect(after.scheduler.managerJobs.holdsState(manager.id))
        #expect(await eventually { !after.scheduler.managerJobs.holdsState(manager.id) })

        let state = try #require(await store.state(for: job.id))
        #expect(state.version != restored)
        #expect(state.files == ["current-round": data("r2\n")])
        #expect(!FileManager.default.fileExists(atPath: after.record(manager.id).path))
        // Once only: a later tick finds nothing left to resume.
        after.scheduler.tick()
        #expect(!after.scheduler.managerJobs.holdsState(manager.id))
        #expect(await store.stateSaveCount == 2)
        gate.release()
    }

    /// A record that can't be read is reported unsaved and dropped, and a run
    /// whose Manager is gone is still saved from its directory.
    @Test @MainActor func aResumeSavesARunWhoseManagerIsGoneAndDropsABadRecord() async throws {
        let root = try tempRoot("resume-gone")
        defer { try? FileManager.default.removeItem(at: root) }
        let job = sharedManagerJob()
        let store = InMemorySharedJobStore(definitions: [job])
        let opened = Opened()
        let a = try machine("machine-a", root: root, opened: opened, store: store)
        let goneID = UUID()
        try JobStateFiles.write(["artifact-url": data("https://claude.ai/artifact/3\n")], to: a.stateDir(goneID))
        try JobStateRunRecord(jobID: job.id, jobName: job.name, version: nil, restoredAt: Date())
            .write(to: a.record(goneID))
        let badID = UUID()
        try JobStateFiles.write(["x": data("1")], to: a.stateDir(badID))
        try data("{not json").write(to: a.record(badID))

        a.scheduler.tick()
        #expect(await eventually { !a.scheduler.managerJobs.holdsState(goneID) })

        #expect(await store.state(for: job.id)?.files == ["artifact-url": data("https://claude.ai/artifact/3\n")])
        #expect(!FileManager.default.fileExists(atPath: a.record(goneID).path))
        #expect(!FileManager.default.fileExists(atPath: a.record(badID).path))
        #expect(!a.scheduler.managerJobs.holdsState(badID))
        #expect(await store.stateSaveCount == 1)
    }

    /// A fresh Manager that launched without its first prompt never started
    /// its run: its restored state and record are dropped, unsaved.
    @Test @MainActor func anUnseededManagerDropsItsState() async throws {
        let root = try tempRoot("unseeded")
        defer { try? FileManager.default.removeItem(at: root) }
        let job = sharedManagerJob()
        let store = InMemorySharedJobStore(definitions: [job])
        await store.seedState(jobID: job.id, files: ["a": data("1")])
        let opened = Opened()
        let a = try machine("machine-a", root: root, opened: opened, store: store)
        a.scheduler.managerJobs.briefWritten = { _ in false }
        await a.shared.refresh()

        await #expect(throws: JobScheduler.RunNowError.self) {
            _ = try await a.scheduler.runNowReporting(job.id)
        }
        let manager = try #require(opened.managers.first)
        #expect(!FileManager.default.fileExists(atPath: a.stateDir(manager.id).path))
        #expect(!FileManager.default.fileExists(atPath: a.record(manager.id).path))
        #expect(!a.scheduler.managerJobs.holdsState(manager.id))
    }
}
