import Foundation
import Testing
import CrowCore
import CrowPersistence
@testable import CrowEngine

// CROW-1607 / ADR 0036: two schedulers racing for the same shared job fire it
// once per period; local jobs behave as before.

@MainActor
private final class Launches {
    var runs: [(job: UUID, machine: String)] = []
    var ranLocally: [UUID] = []
}

private func tempRoot(_ label: String) throws -> URL {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("crow-1607-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

/// A shared hourly job whose current period opened an hour ago.
private func hourlySharedJob(name: String = "brief") -> JobConfig {
    JobConfig(
        name: name, workspace: "W", repo: "o/r", prompts: ["go"],
        schedule: .interval(seconds: 3600),
        createdAt: Date().addingTimeInterval(-2 * 3600 - 60),
        shared: true, timeZone: "UTC")
}

/// One machine: its own AppState, SessionService and scheduler, a shared jobs
/// service over `store`, and a launcher stub that records instead of spawning.
@MainActor
private func machine(
    _ name: String,
    root: URL,
    launches: Launches,
    store: @escaping (SharedJobsSettings, String) -> any SharedJobStore
) -> (scheduler: JobScheduler, shared: SharedJobsService) {
    let appState = AppState()
    let sessions = SessionService(
        store: JSONStore(directory: root.appendingPathComponent("store-\(name)")), appState: appState)
    let scheduler = JobScheduler(appState: appState, sessionService: sessions)
    let shared = SharedJobsService(
        devRoot: root.path,
        settingsProvider: { SharedJobsSettings(workspace: "W", repo: "o/r") },
        storeFactory: store)
    scheduler.sharedJobs = shared
    scheduler.devRootProvider = { root.path }
    // Any run record (CROW-1606) is a local write; a shared run makes none.
    scheduler.onJobRun = { id, _, _ in launches.ranLocally.append(id) }
    scheduler.launchJob = { job, _, _ in
        launches.runs.append((job.id, name))
        return JobLaunch(sessionID: UUID(), terminalID: UUID(), runtime: .terminal)
    }
    return (scheduler, shared)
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

/// Let every claim/launch task the ticks spawned finish.
@MainActor
private func settle(_ seconds: Double = 0.3) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}

@Suite struct SharedJobSchedulerTests {
    @Test @MainActor func twoSchedulersRacingFireASharedJobOnce() async throws {
        let root = try tempRoot("race")
        let job = hourlySharedJob()
        let store = InMemorySharedJobStore(definitions: [job])
        let launches = Launches()
        let a = machine("machine-a", root: root, launches: launches) { _, _ in store.handle(machine: "machine-a") }
        let b = machine("machine-b", root: root, launches: launches) { _, _ in store.handle(machine: "machine-b") }
        await a.shared.refresh()
        await b.shared.refresh()

        a.scheduler.tick()
        b.scheduler.tick()
        #expect(await eventually { launches.runs.count == 1 })
        await settle()

        // Later ticks in the same period fire nothing more, on either machine.
        for _ in 0..<3 {
            a.scheduler.tick()
            b.scheduler.tick()
            await settle(0.1)
        }
        #expect(launches.runs.count == 1)
        #expect(launches.runs.first?.job == job.id)
        #expect(await store.claimCount == 1)
        // A shared run is its claim, never a local lastRunAt write.
        #expect(launches.ranLocally.isEmpty)
    }

    @Test @MainActor func aRestartedMachineDoesNotRefireAHeldPeriod() async throws {
        let root = try tempRoot("restart")
        let job = hourlySharedJob()
        let store = InMemorySharedJobStore(definitions: [job])
        let launches = Launches()
        let first = machine("machine-a", root: root, launches: launches) { _, _ in store.handle(machine: "machine-a") }
        await first.shared.refresh()
        first.scheduler.tick()
        #expect(await eventually { launches.runs.count == 1 })

        // Same machine, fresh process: no in-memory memory of the period.
        let restarted = machine("machine-a", root: root, launches: launches) { _, _ in store.handle(machine: "machine-a") }
        await restarted.shared.refresh()
        restarted.scheduler.tick()
        await settle()
        #expect(launches.runs.count == 1)
    }

    @Test @MainActor func anUnreachableStoreFiresNothingUntilItIsBack() async throws {
        let root = try tempRoot("offline")
        let store = InMemorySharedJobStore(definitions: [hourlySharedJob()])
        let launches = Launches()
        let a = machine("machine-a", root: root, launches: launches) { _, _ in store.handle(machine: "machine-a") }
        a.scheduler.claimRetryDelay = 0
        await a.shared.refresh()

        await store.setReachable(false)
        a.scheduler.tick()
        await settle()
        #expect(launches.runs.isEmpty)
        #expect(await store.claimCount == 0)

        await store.setReachable(true)
        a.scheduler.tick()
        #expect(await eventually { launches.runs.count == 1 })
    }

    @Test @MainActor func aMachineThatCannotRunTheJobNeverClaimsIt() async throws {
        let root = try tempRoot("cannot-run")
        let store = InMemorySharedJobStore(definitions: [hourlySharedJob()])
        let launches = Launches()
        let a = machine("machine-a", root: root, launches: launches) { _, _ in store.handle(machine: "machine-a") }
        a.scheduler.canRunProvider = { _ in false }
        await a.shared.refresh()
        a.scheduler.tick()
        await settle()
        #expect(launches.runs.isEmpty)
        #expect(await store.claimCount == 0)
    }

    /// A Manager belongs to one machine (CROW-1606), so the RPCs never share a
    /// Manager job. A definition that targets one anyway (a hand edit, a newer
    /// build) is never claimed, so no period is spent on it.
    @Test @MainActor func aSharedDefinitionThatTargetsAManagerIsNeverClaimed() async throws {
        let root = try tempRoot("manager-target")
        var existing = hourlySharedJob(name: "existing")
        existing.target = .manager(sessionID: UUID())
        existing.repo = ""
        var fresh = hourlySharedJob(name: "fresh")
        fresh.target = .newManager
        fresh.repo = ""
        let store = InMemorySharedJobStore(definitions: [existing, fresh])
        let launches = Launches()
        let a = machine("machine-a", root: root, launches: launches) { _, _ in store.handle(machine: "machine-a") }
        await a.shared.refresh()
        #expect(a.shared.definitions.count == 2)
        a.scheduler.tick()
        await settle()
        #expect(launches.runs.isEmpty)
        #expect(await store.claimCount == 0)
    }

    @Test @MainActor func localJobsStillFireOnEveryMachineAndRecordLastRun() async throws {
        let root = try tempRoot("local")
        let store = InMemorySharedJobStore()
        let launches = Launches()
        let local = JobConfig(
            name: "local", workspace: "W", repo: "o/r", prompts: ["x"],
            schedule: .interval(seconds: 3600), createdAt: Date().addingTimeInterval(-7200))
        let a = machine("machine-a", root: root, launches: launches) { _, _ in store.handle(machine: "machine-a") }
        let b = machine("machine-b", root: root, launches: launches) { _, _ in store.handle(machine: "machine-b") }
        a.scheduler.jobsProvider = { [local] }
        b.scheduler.jobsProvider = { [local] }
        a.scheduler.tick()
        b.scheduler.tick()
        #expect(await eventually { launches.runs.count == 2 })
        #expect(await eventually { launches.ranLocally == [local.id, local.id] })
        #expect(await store.claimCount == 0)
    }

    @Test func claimDueSkipsSettledBackedOffAndUnshared() {
        let job = hourlySharedJob()
        let now = Date()
        let period = SharedJobPeriod.current(for: job, at: now)
        #expect(period != nil)
        func due(_ job: JobConfig, inFlight: Bool = false, canRun: Bool = true,
                 settled: String? = nil, retryAfter: Date? = nil) -> SharedJobPeriod? {
            JobScheduler.sharedClaimDue(
                job: job, now: now, inFlight: inFlight, canRun: canRun,
                settledPeriod: settled, retryAfter: retryAfter)
        }
        #expect(due(job) == period)
        #expect(due(job, inFlight: true) == nil)
        #expect(due(job, canRun: false) == nil)
        #expect(due(job, settled: period?.key) == nil)
        #expect(due(job, settled: "i0") == period)
        #expect(due(job, retryAfter: now.addingTimeInterval(60)) == nil)
        #expect(due(job, retryAfter: now.addingTimeInterval(-1)) == period)
        var disabled = job
        disabled.enabled = false
        #expect(due(disabled) == nil)
        var local = job
        local.shared = false
        #expect(due(local) == nil)
    }
}

// MARK: - Git store

/// A bare "remote" and two clones of it, as two operators' machines would have.
private func gitRemote(_ label: String) async throws -> (root: URL, a: String, b: String) {
    let root = try tempRoot(label)
    let bare = root.appendingPathComponent("remote.git").path
    let a = root.appendingPathComponent("a").path
    let b = root.appendingPathComponent("b").path
    for args in [["git", "init", "--bare", "--quiet", bare],
                 ["git", "clone", "--quiet", bare, a],
                 ["git", "clone", "--quiet", bare, b]] {
        let result = try await GitResult.run(args, stdin: nil, timeout: 30)
        #expect(result.ok, "\(args.joined(separator: " ")): \(result.message)")
    }
    return (root, a, b)
}

@Suite(.serialized) struct GitSharedJobStoreTests {
    @Test func twoClonesRacingForOnePeriodYieldExactlyOneWinner() async throws {
        let (_, a, b) = try await gitRemote("git-claim")
        let storeA = GitSharedJobStore(repoPath: a, machine: "machine-a")
        let storeB = GitSharedJobStore(repoPath: b, machine: "machine-b")
        let id = UUID()
        for day in 1...3 {
            let period = String(format: "d2026-12-%02d", day)
            let at = Date(timeIntervalSince1970: 1_764_600_000 + Double(day) * 86_400)
            async let ra = storeA.claim(jobID: id, jobName: "brief", period: period, at: at)
            async let rb = storeB.claim(jobID: id, jobName: "brief", period: period, at: at)
            let results = await [ra, rb]
            var winners: [SharedJobRun] = []
            var losers: [SharedJobRun?] = []
            for result in results {
                switch result {
                case .won(let run): winners.append(run)
                case .lost(let holder): losers.append(holder)
                case .unreachable(let why): Issue.record("unreachable: \(why)")
                }
            }
            #expect(winners.count == 1, "period \(period): \(results)")
            #expect(losers.count == 1)
            #expect(losers.first??.machine == winners.first?.machine)

            // Both machines see the same holder after a fetch.
            let seenByA = try await storeA.load().run(for: id, period: period)
            let seenByB = try await storeB.load().run(for: id, period: period)
            #expect(seenByA?.machine == winners.first?.machine)
            #expect(seenByB?.machine == winners.first?.machine)
        }
        let snapshot = try await storeA.load()
        #expect(snapshot.lastRun(for: id)?.period == "d2026-12-03")
    }

    @Test func concurrentDefinitionEditsBothLand() async throws {
        let (_, a, b) = try await gitRemote("git-update")
        let storeA = GitSharedJobStore(repoPath: a, machine: "machine-a")
        let storeB = GitSharedJobStore(repoPath: b, machine: "machine-b")
        let jobA = hourlySharedJob(name: "from-a")
        let jobB = hourlySharedJob(name: "from-b")
        async let ua = storeA.update { $0 + [jobA] }
        async let ub = storeB.update { $0 + [jobB] }
        _ = try await (ua, ub)
        for store in [storeA, storeB] {
            let names = try await store.load().definitions.map(\.name).sorted()
            #expect(names == ["from-a", "from-b"])
        }
        // An edit and a delete from the other machine.
        try await storeB.update { jobs in
            jobs.map { var j = $0; if j.id == jobA.id { j.enabled = false }; return j }
        }
        try await storeA.update { jobs in jobs.filter { $0.id != jobB.id } }
        let final = try await storeB.load().definitions
        #expect(final.map(\.id) == [jobA.id])
        #expect(final.first?.enabled == false)
    }

    @Test func anUnreachableRemoteRefusesToClaimOrEdit() async throws {
        let (root, a, _) = try await gitRemote("git-offline")
        try FileManager.default.removeItem(at: root.appendingPathComponent("remote.git"))
        let store = GitSharedJobStore(repoPath: a, machine: "machine-a")
        let result = await store.claim(jobID: UUID(), jobName: "brief", period: "i1", at: Date())
        guard case .unreachable = result else {
            Issue.record("expected unreachable, got \(result)")
            return
        }
        await #expect(throws: SharedJobStoreError.self) {
            try await store.update { $0 + [hourlySharedJob()] }
        }
    }

    @Test func oldClaimsArePrunedByTheWinner() async throws {
        let (_, a, b) = try await gitRemote("git-prune")
        let storeA = GitSharedJobStore(repoPath: a, machine: "machine-a", keepRunsPerJob: 2)
        let storeB = GitSharedJobStore(repoPath: b, machine: "machine-b")
        let id = UUID()
        let base = Date().addingTimeInterval(-3600)
        for n in 1...4 {
            _ = await storeA.claim(jobID: id, jobName: "brief", period: "i1765000000-\(n)", at: base.addingTimeInterval(Double(n)))
        }
        let periods = try await storeB.load().runs.filter { $0.jobID == id }.map(\.period).sorted()
        #expect(periods == ["i1765000000-3", "i1765000000-4"])
    }

    @Test @MainActor func twoSchedulersOverGitFireASharedJobOnce() async throws {
        let (root, a, b) = try await gitRemote("git-schedulers")
        let job = hourlySharedJob()
        // Published two hours ago, so a period is open now.
        let past = job.createdAt
        try await GitSharedJobStore(repoPath: a, machine: "setup", now: { past }).update { _ in [job] }
        let launches = Launches()
        let ma = machine("machine-a", root: root, launches: launches) { _, _ in
            GitSharedJobStore(repoPath: a, machine: "machine-a")
        }
        let mb = machine("machine-b", root: root, launches: launches) { _, _ in
            GitSharedJobStore(repoPath: b, machine: "machine-b")
        }
        await ma.shared.refresh()
        await mb.shared.refresh()
        #expect(ma.shared.definitions.map(\.id) == [job.id])
        #expect(mb.shared.definitions.map(\.id) == [job.id])

        ma.scheduler.tick()
        mb.scheduler.tick()
        #expect(await eventually { launches.runs.count == 1 })
        await settle(1.5)
        ma.scheduler.tick()
        mb.scheduler.tick()
        await settle(1.5)
        #expect(launches.runs.count == 1)

        // Both operators see who ran it.
        await ma.shared.refresh()
        await mb.shared.refresh()
        let winner = launches.runs.first?.machine
        #expect(ma.shared.lastRun(for: job.id)?.machine == winner)
        #expect(mb.shared.lastRun(for: job.id)?.machine == winner)
    }
}

/// Regressions from the review of PR #1610, over a real bare repo.
@Suite(.serialized) struct GitSharedJobReviewTests {
    /// R1: after a schedule edit, the winner's prune deleted the claim it had
    /// just made, and the other machine then won the same period.
    @Test func aClaimMadeAfterAScheduleEditStaysHeld() async throws {
        let (_, a, b) = try await gitRemote("git-r1")
        let storeA = GitSharedJobStore(repoPath: a, machine: "machine-a", keepRunsPerJob: 2)
        let storeB = GitSharedJobStore(repoPath: b, machine: "machine-b", keepRunsPerJob: 2)
        let id = UUID()
        let base = Date().addingTimeInterval(-3600)
        // Interval claims, then the job moves to daily (whose key sorts first
        // as text), then back to a lengthened interval (whose index drops).
        for (offset, period) in [(0.0, "i1765000000-10"), (1, "i1765000000-11")] {
            _ = await storeA.claim(jobID: id, jobName: "brief", period: period, at: base.addingTimeInterval(offset))
        }
        for (offset, period) in [(2.0, "d2026-12-08"), (3, "i1765090000-1")] {
            let first = await storeA.claim(jobID: id, jobName: "brief", period: period, at: base.addingTimeInterval(offset))
            guard case .won = first else { Issue.record("\(period): A should win, got \(first)"); continue }
            let second = await storeB.claim(jobID: id, jobName: "brief", period: period, at: base.addingTimeInterval(offset))
            guard case .lost(let holder) = second else {
                Issue.record("\(period): B must lose a held period, got \(second)")
                continue
            }
            #expect(holder?.machine == "machine-a")
        }
    }

    /// Y4: a host that refuses `refs/crow/*` is a refusal, not a lost race.
    @Test func aHostThatRefusesCrowRefsSaysSo() async throws {
        let (root, a, _) = try await gitRemote("git-refused")
        let hook = root.appendingPathComponent("remote.git/hooks/update")
        try """
        #!/bin/sh
        case "$1" in refs/crow/*) echo "refs/crow is not allowed here" >&2; exit 1;; esac
        exit 0

        """.write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        let store = GitSharedJobStore(repoPath: a, machine: "machine-a")

        let started = Date()
        do {
            try await store.update { $0 + [hourlySharedJob()] }
            Issue.record("the host refused the ref, so the edit must fail")
        } catch let error as SharedJobStoreError {
            guard case .refused(let message) = error else {
                Issue.record("expected .refused, got \(error)")
                return
            }
            #expect(message.contains("not allowed"), "\(message)")
        }
        // One push and one fetch, not five retries.
        #expect(Date().timeIntervalSince(started) < 20)

        let claim = await store.claim(jobID: UUID(), jobName: "brief", period: "d2026-12-08", at: Date())
        guard case .unreachable(let why) = claim else {
            Issue.record("expected unreachable, got \(claim)")
            return
        }
        #expect(why.contains("refused"), "\(why)")
    }

    /// Y3: every edit names the operator, in the definition and in the commit.
    @Test func anEditRecordsWhoMadeIt() async throws {
        let (_, a, b) = try await gitRemote("git-editor")
        for (key, value) in [("user.name", "Dana Ops"), ("user.email", "dana@example.com")] {
            _ = try await GitResult.run(["git", "-C", a, "config", key, value], stdin: nil, timeout: 30)
        }
        let storeA = GitSharedJobStore(repoPath: a, machine: "machine-a")
        let job = hourlySharedJob()
        try await storeA.update { $0 + [job] }

        let seen = try #require(try await GitSharedJobStore(repoPath: b, machine: "machine-b").load().definitions.first)
        #expect(seen.sharedRecord?.editedBy == "Dana Ops")
        #expect(seen.sharedRecord?.editedOn == "machine-a")
        let log = try await GitResult.run(
            ["git", "-C", b, "log", "-1", "--format=%an <%ae>%n%B", SharedJobRefs.mirror(of: SharedJobRefs.definitions)],
            stdin: nil, timeout: 30)
        #expect(log.stdout.hasPrefix("Dana Ops <dana@example.com>"), "\(log.stdout)")
        #expect(log.stdout.contains("Changed: brief"), "\(log.stdout)")
    }

    @Test func credentialsNeverShowInTheRemoteURL() {
        #expect(GitSharedJobStore.withoutCredentials("https://x-access-token:ghp_TEST@github.com/o/r.git")
            == "https://github.com/o/r.git")
        #expect(GitSharedJobStore.withoutCredentials("https://github.com/o/r@v1.git") == "https://github.com/o/r@v1.git")
        #expect(GitSharedJobStore.withoutCredentials("git@github.com:o/r.git") == "git@github.com:o/r.git")
    }
}
