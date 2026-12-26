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
    /// crowd's own folder of run records, beside its `store.json`.
    let recordsDir: URL

    func stateDir(_ sessionID: UUID) -> URL { JobStatePaths.dir(sessionID: sessionID, devRoot: devRoot) }
    func record(_ sessionID: UUID) -> URL { JobStateRunRecord.url(sessionID: sessionID, in: recordsDir) }

    /// A run record as the restore writes it, for a directory made the way
    /// crowd makes it.
    func leaveRecord(_ sessionID: UUID, job: JobConfig, files: [String: Data]) throws {
        // Its handle is dropped at once, as a restart drops it.
        let identity = try JobStateDirectory.create(sessionID: sessionID, devRoot: devRoot, files: files).identity
        try FileManager.default.createDirectory(at: recordsDir, withIntermediateDirectories: true)
        try JobStateRunRecord(
            jobID: job.id, jobName: job.name, version: nil, restoredAt: Date(), directory: identity
        ).write(to: record(sessionID))
    }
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
    scheduler.managerJobs.createManager = { managerName, cwd, prompt, _, sessionID, _ in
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
    return Machine(
        scheduler: scheduler, shared: shared, appState: appState, devRoot: devRoot.path,
        recordsDir: scheduler.managerJobs.recordsDirectory)
}

@MainActor
private func eventually(timeout: TimeInterval = 60, _ condition: @MainActor () async -> Bool) async -> Bool {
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
        // crowd's record of the restore is in its own data folder, beside
        // its store, where the agent can't edit it (Y4), and names the
        // directory crowd made.
        #expect(a.recordsDir.path == root.appendingPathComponent("machine-a/store/job-state-runs").path)
        #expect(!a.record(manager.id).path.hasPrefix(directory.deletingLastPathComponent().path))
        let record = try JobStateRunRecord.load(from: a.record(manager.id))
        #expect(record.jobID == job.id)
        #expect(record.version == restoredVersion)
        let made = try FileManager.default.attributesOfItem(atPath: directory.path)
        #expect(record.directory.inode == (made[.systemFileNumber] as? NSNumber)?.uint64Value)
        // Nothing is saved while the run is still under way.
        #expect(await store.stateSaveCount == 1)
        #expect(a.scheduler.managerJobs.holdsState(manager.id))

        gate.release()
        #expect(await eventually { !a.scheduler.managerJobs.holdsState(manager.id) })
        #expect(!FileManager.default.fileExists(atPath: a.record(manager.id).path))
        // The run ends at the save (Y5): the directory is gone, and a pane
        // opened in that Manager now gets no `CROW_JOB_STATE_DIR`.
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        let newPane = SessionSurfaceController.artifactsEnv(sessionID: manager.id, devRoot: a.devRoot)
        #expect(newPane[JobStatePaths.environmentKey] == nil)
        #expect(FileManager.default.fileExists(atPath: directory.deletingLastPathComponent().path),
                "the Manager's own folder stays")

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
        try a.leaveRecord(unresumedID, job: job, files: [:])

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
        #expect(!FileManager.default.fileExists(atPath: after.stateDir(manager.id).path))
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
        try a.leaveRecord(goneID, job: job, files: ["artifact-url": data("https://claude.ai/artifact/3\n")])
        let badID = UUID()
        try a.leaveRecord(badID, job: job, files: ["x": data("1")])
        try data("{not json").write(to: a.record(badID))

        a.scheduler.tick()
        #expect(await eventually { !a.scheduler.managerJobs.holdsState(goneID) })

        #expect(await store.state(for: job.id)?.files == ["artifact-url": data("https://claude.ai/artifact/3\n")])
        #expect(!FileManager.default.fileExists(atPath: a.record(goneID).path))
        #expect(!FileManager.default.fileExists(atPath: a.record(badID).path))
        #expect(!FileManager.default.fileExists(atPath: a.stateDir(goneID).path))
        #expect(!FileManager.default.fileExists(atPath: a.stateDir(badID).path))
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

    /// crow#1980: a shared job's claim says it ran, not how it went. This
    /// machine keeps that itself, publishes none of it, and keeps it over a
    /// restart.
    @Test @MainActor func aSharedJobThatKeepsFailingHereIsKnownHere() async throws {
        let root = try tempRoot("failing")
        defer { try? FileManager.default.removeItem(at: root) }
        let job = sharedManagerJob()
        let store = InMemorySharedJobStore(definitions: [job])
        let opened = Opened()
        let a = try machine("machine-a", root: root, opened: opened, store: store)
        a.shared.runLog = a.scheduler.sharedRuns
        a.scheduler.managerJobs.briefWritten = { _ in false }
        await a.shared.refresh()

        await #expect(throws: JobScheduler.RunNowError.self) { _ = try await a.scheduler.runNowReporting(job.id) }
        #expect(a.shared.failing(job) == nil)
        await #expect(throws: JobScheduler.RunNowError.self) { _ = try await a.scheduler.runNowReporting(job.id) }
        #expect(a.shared.failing(job)?.count == 2)
        #expect(a.shared.failing(job)?.error?.contains("launched without its first prompt") == true)
        #expect(opened.ranLocally.isEmpty, "config.json's history is for local jobs")

        let after = try machine("machine-a", root: root, opened: opened, store: store)
        #expect(after.scheduler.sharedRuns.failing(job)?.count == 2)
        let b = try machine("machine-b", root: root, opened: opened, store: store)
        #expect(b.scheduler.sharedRuns.failing(job) == nil)

        await after.shared.refresh()
        _ = try await after.scheduler.runNowReporting(job.id)
        #expect(after.scheduler.sharedRuns.failing(job) == nil)
    }

    // MARK: - What the agent can do to its directory (R1, Y4)

    /// Starts a seeded run on machine A with its sleeps parked, so a test can
    /// play the agent before the save.
    @MainActor
    private func runUnderWay(root: URL) async throws
        -> (job: JobConfig, store: InMemorySharedJobStore, a: Machine, gate: Gate, manager: UUID)
    {
        let job = sharedManagerJob()
        let store = InMemorySharedJobStore(definitions: [job])
        await store.seedState(jobID: job.id, files: ["backlog-brief/crow/current-round": data("r1\n")])
        let opened = Opened()
        let gate = Gate()
        gate.open = false
        let a = try machine("machine-a", root: root, opened: opened, gate: gate, store: store)
        await a.shared.refresh()
        a.scheduler.tick()
        #expect(await eventually { opened.managers.count == 1 })
        let manager = try #require(opened.managers.first)
        return (job, store, a, gate, manager.id)
    }

    /// The agent swaps its state directory for a link to a folder outside
    /// it. crowd isn't sandboxed, so following it would push that folder to
    /// the shared repo. It is refused: nothing is saved, the target is left
    /// alone, and the link is removed.
    @Test @MainActor func aStateDirectorySwappedForASymlinkIsNotSaved() async throws {
        let root = try tempRoot("swap-symlink")
        defer { try? FileManager.default.removeItem(at: root) }
        let run = try await runUnderWay(root: root)
        let restored = try #require(await run.store.state(for: run.job.id))
        let outside = root.appendingPathComponent("outside")
        let secret: [String: Data] = ["id_ed25519": data("-----BEGIN OPENSSH PRIVATE KEY-----")]
        try JobStateFiles.write(secret, to: outside)
        let directory = run.a.stateDir(run.manager)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: outside)

        run.gate.release()
        #expect(await eventually { !run.a.scheduler.managerJobs.holdsState(run.manager) })

        #expect(await run.store.state(for: run.job.id) == restored)
        #expect(await run.store.stateSaveCount == 1)
        #expect(try JobStateFiles.read(directory: outside) == secret)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: directory.path)) == nil)
        #expect(!FileManager.default.fileExists(atPath: run.a.record(run.manager).path))
    }

    /// The same with a link one folder up: the Manager's own folder swapped
    /// for a link to a look-alike tree outside the dev root.
    @Test @MainActor func aManagerFolderSwappedForASymlinkIsNotSaved() async throws {
        let root = try tempRoot("swap-folder")
        defer { try? FileManager.default.removeItem(at: root) }
        let run = try await runUnderWay(root: root)
        let restored = try #require(await run.store.state(for: run.job.id))
        let lookAlike = root.appendingPathComponent("look-alike")
        try JobStateFiles.write(["secret": data("not the job's")], to: lookAlike.appendingPathComponent("job-state"))
        let folder = run.a.stateDir(run.manager).deletingLastPathComponent()
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: lookAlike)

        run.gate.release()
        #expect(await eventually { !run.a.scheduler.managerJobs.holdsState(run.manager) })

        #expect(await run.store.state(for: run.job.id) == restored)
        #expect(try JobStateFiles.read(directory: lookAlike.appendingPathComponent("job-state"))
            == ["secret": data("not the job's")])
    }

    /// A directory the agent removed and made again isn't the one crowd made.
    @Test @MainActor func aStateDirectoryMadeAgainByTheAgentIsNotSaved() async throws {
        let root = try tempRoot("remade")
        defer { try? FileManager.default.removeItem(at: root) }
        let run = try await runUnderWay(root: root)
        let restored = try #require(await run.store.state(for: run.job.id))
        let directory = run.a.stateDir(run.manager)
        try FileManager.default.removeItem(at: directory)
        try JobStateFiles.write(["backlog-brief/crow/current-round": data("r9\n")], to: directory)

        run.gate.release()
        #expect(await eventually { !run.a.scheduler.managerJobs.holdsState(run.manager) })

        #expect(await run.store.state(for: run.job.id) == restored)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    /// A hard link reads as a plain file, but its content is a file from
    /// anywhere the agent could link from. It is refused, and the file it
    /// shares with is left alone.
    @Test @MainActor func aHardLinkedFileIsNotSaved() async throws {
        let root = try tempRoot("hard-link")
        defer { try? FileManager.default.removeItem(at: root) }
        let run = try await runUnderWay(root: root)
        let restored = try #require(await run.store.state(for: run.job.id))
        let outside = root.appendingPathComponent("credentials")
        try data("token=sk-citadel-TESTTESTTEST").write(to: outside)
        try FileManager.default.linkItem(
            at: outside, to: run.a.stateDir(run.manager).appendingPathComponent("backlog-brief/crow/config.json"))

        run.gate.release()
        #expect(await eventually { !run.a.scheduler.managerJobs.holdsState(run.manager) })

        #expect(await run.store.state(for: run.job.id) == restored)
        #expect(await run.store.stateSaveCount == 1)
        #expect(try Data(contentsOf: outside) == data("token=sk-citadel-TESTTESTTEST"))
    }

    /// Y4: a record the agent writes where the old build kept it, in its own
    /// folder, aimed at another job's state, is never read. Only crowd's own
    /// records are resumed.
    @Test @MainActor func aRecordTheAgentWritesIsIgnored() async throws {
        let root = try tempRoot("forged-record")
        defer { try? FileManager.default.removeItem(at: root) }
        let victim = sharedManagerJob()
        let store = InMemorySharedJobStore(definitions: [victim])
        await store.seedState(jobID: victim.id, files: ["keep": data("1")])
        let opened = Opened()
        let a = try machine("machine-a", root: root, opened: opened, store: store)
        let managerID = UUID()
        let identity = try JobStateDirectory.create(
            sessionID: managerID, devRoot: a.devRoot, files: ["keep": data("overwritten")]).identity
        try JobStateRunRecord(
            jobID: victim.id, jobName: victim.name, version: nil, restoredAt: Date(), directory: identity
        ).write(to: a.stateDir(managerID).deletingLastPathComponent().appendingPathComponent("job-state.run.json"))

        a.scheduler.tick()
        await settle()

        #expect(!a.scheduler.managerJobs.holdsState(managerID))
        #expect(await store.state(for: victim.id)?.files == ["keep": data("1")])
        #expect(await store.stateSaveCount == 1)
    }
}
