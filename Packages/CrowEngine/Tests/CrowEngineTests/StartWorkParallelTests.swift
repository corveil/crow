import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// `start-work` makes its reads and its `git fetch` at once instead of one
/// after another. What it reports, and what it leaves behind, stays the same.
@Suite("Start work: reads and fetch at once")
struct StartWorkParallelTests {
    static let url = "https://github.com/acme/api/issues/45"
    static let ok = StartWorkRunnerTests.ok
    static let fetched = StartWorkSetupRun(exitCode: 0, stdout: #"{"status":"ok"}"#, stderr: "")
    static let notFetched = StartWorkSetupRun(
        exitCode: 1, stdout: #"{"status":"error","step":"git_fetch","message":"no route"}"#, stderr: "")

    private func runner(_ io: StartWorkIO, gate: ChildSpawnFetchGate = ChildSpawnFetchGate()) -> StartWorkRunner {
        var config = AppConfig()
        config.workspaces = [StartWorkRunnerTests.workspace]
        return StartWorkRunner(devRoot: "/dev", config: config, io: io, claims: StartWorkClaims(), fetchGate: gate)
    }

    /// Every read answers only once all five are under way, so a run that
    /// made them one after another would never get past the first.
    @Test func theReadsAndTheFetchRunAtOnce() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [Self.ok]
        let gauge = Gauge()
        let base = fake.io
        var io = base
        let together: @Sendable () async -> Void = { await gauge.enter(); await gauge.waitForPeak(5) }
        io.fetchIssue = { await together(); return await base.fetchIssue($0, $1) }
        io.signedInLogin = { await together(); return await base.signedInLogin($0) }
        io.defaultBranch = { await together(); return await base.defaultBranch($0) }
        io.openPRs = { await together(); return await base.openPRs($0, $1) }
        io.fetchOrigin = { _, _ in await together(); return Self.fetched }
        let result = await runner(io).run(StartWorkRequest(url: Self.url, unattended: true))
        #expect(result["status"] == .string("ok"))
        #expect(await gauge.peak == 5)
    }

    /// A ticket that can't be read is reported at once, whatever else is
    /// stuck, and before a failure of a read that used to come after it.
    @Test func aFailedTicketReadWaitsForNothingElse() async {
        let fake = FakeStartWorkIO()
        fake.issue = .failure(StartWorkIOError("HTTP 404"))
        fake.prs = .failure(StartWorkIOError("search is down"))
        let stuck = Latch()
        var io = fake.io
        io.defaultBranch = { _ in await stuck.wait(); return "main" }
        io.fetchOrigin = { _, _ in await stuck.wait(); return Self.fetched }
        // Would hang here if it waited for them: nothing opens the latch yet.
        let result = await runner(io).run(StartWorkRequest(url: Self.url))
        await stuck.open()
        #expect(result["step"] == .string("fetch_ticket"))
        #expect(result["message"] == .string("Could not read \(Self.url): HTTP 404"))
        #expect(result["retries"] == .array([]))
        #expect(fake.with { fake.setupCalls.isEmpty })
    }

    /// The same for the refusals after the reads: a failed PR search, and a
    /// worktree that is already there.
    @Test func laterRefusalsDontWaitForTheFetch() async {
        let stuck = Latch()
        let search = FakeStartWorkIO()
        search.prs = .failure(StartWorkIOError("search is down"))
        let there = FakeStartWorkIO()
        there.existing = ["/dev/Corveil/acme-api-45-fix-tab-url-hash"]
        var searchIO = search.io, thereIO = there.io
        searchIO.fetchOrigin = { _, _ in await stuck.wait(); return Self.fetched }
        thereIO.fetchOrigin = searchIO.fetchOrigin
        let first = await runner(searchIO).run(StartWorkRequest(url: Self.url))
        let second = await runner(thereIO).run(StartWorkRequest(url: Self.url))
        await stuck.open()
        #expect(first["message"]?.stringValue?.hasPrefix("Could not list open pull requests on acme/api") == true)
        #expect(second["step"] == .string("resolve_names"))
        #expect(search.with { search.setupCalls.isEmpty } && there.with { there.setupCalls.isEmpty })
        #expect(there.with { there.files.keys.allSatisfy { !$0.contains("prompts") } })
    }

    /// setup.sh skips its own fetch only on the first run: a retry fetches.
    @Test func setupIsToldOriginIsFetchedOnce() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [
            #"{"status":"error","step":"add_worktree","message":"timeout","partial":{"session_id":"S9"}}"#, Self.ok,
        ]
        let scripts = Lines()
        var io = fake.io
        io.fetchOrigin = { script, clone in scripts.add("\(script) \(clone)"); return Self.fetched }
        let result = await runner(io).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("ok"))
        #expect(fake.call(0).contains("--origin-fetched"))
        #expect(!fake.call(1).contains("--origin-fetched"))
        #expect(scripts.all == ["/dev/.claude/skills/crow-workspace/setup.sh /dev/Corveil/acme-api"])
    }

    /// An early fetch that failed is the first try: setup.sh makes the next,
    /// and its error is the one reported.
    @Test func afterAFailedEarlyFetchSetupFetches() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [Self.ok]
        var io = fake.io
        io.fetchOrigin = { _, _ in Self.notFetched }
        let result = await runner(io).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("ok"))
        #expect(!fake.call(0).contains("--origin-fetched"))
        #expect(result["retries"] == .array([.string("git-fetch")]))

        fake.setupResults = [
            #"{"status":"error","step":"git_fetch","message":"git fetch origin failed: no route", "retries": ["git-fetch"]}"#,
        ]
        let failed = await runner(io).run(StartWorkRequest(url: Self.url))
        #expect(failed["step"] == .string("git_fetch"))
        #expect(failed["message"] == .string("git fetch origin failed: no route"))
        #expect(failed["retries"] == .array([.string("git-fetch")]))
    }

    /// Two starts and a spawn-child in one clone fetch one at a time.
    @Test func startsInOneCloneFetchOneAtATime() async {
        let gate = ChildSpawnFetchGate(retryDelayNanoseconds: 0)
        let gauge = Gauge()
        let fetch: @Sendable () async -> Void = {
            await gauge.enter()
            try? await Task.sleep(nanoseconds: 30_000_000)
            await gauge.leave()
        }
        let first = FakeStartWorkIO(), second = FakeStartWorkIO()
        first.setupResults = [Self.ok]
        second.setupResults = [Self.ok]
        var firstIO = first.io, secondIO = second.io
        firstIO.fetchOrigin = { _, _ in await fetch(); return Self.fetched }
        secondIO.fetchOrigin = firstIO.fetchOrigin
        async let a = runner(firstIO, gate: gate).run(StartWorkRequest(url: Self.url))
        async let b = runner(secondIO, gate: gate).run(StartWorkRequest(url: Self.url))
        async let c = gate.fetch(["fetch", "origin"], in: "/dev/Corveil/acme-api") { _, _ in
            await fetch()
            return .success("")
        }
        let results = await (a, b, c)
        #expect(results.0["status"] == .string("ok") && results.1["status"] == .string("ok"))
        #expect(results.2 == .success(""))
        #expect(await gauge.peak == 1)
        #expect(await gauge.total == 3)
    }

    /// A start's fetch has no time limit, but a stuck one holds the clone's
    /// queue only so long, and isn't stopped.
    @Test func aStuckStartFetchDoesntHoldTheQueue() async {
        let gate = ChildSpawnFetchGate(retryDelayNanoseconds: 0, limitNanoseconds: 100_000_000)
        let entered = Latch(), stuck = Latch()
        let slow = Task {
            await gate.queued(in: "/clone") { () -> Bool in
                await entered.open()
                await stuck.wait()
                return Task.isCancelled
            }
        }
        await entered.wait()
        // Would hang if the stuck fetch held the queue.
        let next = await gate.fetch(["fetch", "origin"], in: "/clone") { _, _ in .success("fetched") }
        #expect(next == .success("fetched"))
        await stuck.open()
        #expect(await slow.value == false)
    }

    @Test func noMoreReadsThanTheLimitRunAtOnce() async {
        let limit = StartWorkReadLimit(3)
        let gauge = Gauge()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    await limit.run {
                        await gauge.enter()
                        try? await Task.sleep(nanoseconds: 5_000_000)
                        await gauge.leave()
                    }
                }
            }
        }
        #expect(await gauge.peak <= 3)
        #expect(await gauge.total == 20)
    }

    /// The live fetch, on a real clone whose origin moved: the bundled
    /// setup.sh takes --fetch-only, and two at once both work.
    @Test func theLiveFetchBringsTheCloneUpToDate() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("crow-early-fetch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("skills/crow-workspace/setup.sh").path
        let source = dir.appendingPathComponent("src").path, clone = dir.appendingPathComponent("clone").path
        func git(_ args: String...) async -> String {
            let run = await StartWorkProcess.run(
                ["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"] + args,
                cwd: dir.path)
            #expect(run.exitCode == 0, "git \(args): \(run.stderr)")
            return run.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = await git("init", "-q", "-b", "main", source)
        _ = await git("-C", source, "commit", "-q", "--allow-empty", "-m", "one")
        _ = await git("clone", "-q", source, clone)
        _ = await git("-C", source, "commit", "-q", "--allow-empty", "-m", "two")

        let fetchOrigin = try #require(StartWorkIO.live().fetchOrigin)
        async let first = fetchOrigin(script, clone)
        async let second = fetchOrigin(script, clone)
        let runs = await [first, second]
        #expect(runs.map(\.exitCode) == [0, 0])
        let local = await git("-C", clone, "rev-parse", "origin/main")
        let remote = await git("-C", source, "rev-parse", "main")
        #expect(local == remote)
    }

    @Test func warningsReadAsOneLine() {
        #expect(StartWorkRunner.warningText(["status": .string("ok")]) == nil)
        #expect(StartWorkRunner.warningText(["warnings": .array([])]) == nil)
        #expect(StartWorkRunner.warningText(["warnings": .array([.string("a"), .string("b")])]) == "a; b")
    }
}

// MARK: - Helpers

/// How many are in at once, and the most there were.
private actor Gauge {
    private var now = 0
    private(set) var peak = 0
    private(set) var total = 0
    private var waiting: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func enter() {
        now += 1
        total += 1
        peak = max(peak, now)
        let ready = waiting.filter { $0.target <= peak }
        waiting.removeAll { $0.target <= peak }
        ready.forEach { $0.continuation.resume() }
    }

    func leave() { now -= 1 }

    func waitForPeak(_ target: Int) async {
        guard peak < target else { return }
        await withCheckedContinuation { waiting.append((target, $0)) }
    }
}

/// Holds everyone who waits until it opens.
private actor Latch {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}
