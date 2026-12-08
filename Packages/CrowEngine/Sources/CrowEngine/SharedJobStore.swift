import CrowCore
import Foundation

// Shared jobs storage (CROW-1607, ADR 0036). `SharedJobStore` is the seam the
// scheduler and the `job-*` RPCs go through; `GitSharedJobStore` is the
// production store and `InMemorySharedJobStore` backs tests.

/// What a store knows after a fetch: the shared definitions and every claim.
public struct SharedJobsSnapshot: Sendable, Equatable {
    public var definitions: [JobConfig]
    public var runs: [SharedJobRun]

    public init(definitions: [JobConfig] = [], runs: [SharedJobRun] = []) {
        self.definitions = definitions
        self.runs = runs
    }

    /// The claim for one job's period, if any machine holds it.
    public func run(for jobID: UUID, period: String) -> SharedJobRun? {
        runs.first { $0.jobID == jobID && $0.period == period }
    }

    /// A job's newest claim: "last run by X at T".
    public func lastRun(for jobID: UUID) -> SharedJobRun? {
        runs.filter { $0.jobID == jobID }.max { a, b in
            a.period == b.period
                ? a.claimedAt < b.claimedAt
                : SharedJobPeriod.isOlder(a.period, than: b.period)
        }
    }
}

/// The outcome of trying to claim a period.
public enum SharedJobClaimResult: Sendable, Equatable {
    /// This machine holds the period and must fire the job.
    case won(SharedJobRun)
    /// Another machine (or this one, before a restart) already holds it. The
    /// holder's claim when it could be read.
    case lost(SharedJobRun?)
    /// The store couldn't be reached, or refused the ref. Nothing fires; the
    /// period stays open for a later try (ADR 0036: fail closed).
    case unreachable(String)
}

public enum SharedJobStoreError: Error, LocalizedError, Equatable {
    case notConfigured
    case repoMissing(String)
    case unreachable(String)
    case conflict(String)
    case invalidDocument(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            "Shared jobs aren't set up on this machine. Run `crow job shared-repo set --workspace <ws> --repo <owner/repo>`."
        case .repoMissing(let path):
            "The shared jobs repo isn't cloned at \(path)"
        case .unreachable(let message):
            "The shared jobs repo couldn't be reached: \(message)"
        case .conflict(let message):
            "Shared jobs changed on another machine while saving: \(message)"
        case .invalidDocument(let message):
            "The shared jobs file couldn't be read: \(message)"
        }
    }
}

/// Where shared definitions and claims live. Every method is safe to call from
/// two machines at once: `update` and `claim` are compare-and-swap.
public protocol SharedJobStore: Sendable {
    /// Fetch the latest definitions and claims.
    func load() async throws -> SharedJobsSnapshot
    /// What the last successful fetch saw, without touching the network.
    func loadLocal() async throws -> SharedJobsSnapshot
    /// Apply `change` to the latest definitions and publish the result,
    /// retrying when another machine published in between. Returns what was
    /// published.
    func update(_ change: @escaping @Sendable ([JobConfig]) throws -> [JobConfig]) async throws -> [JobConfig]
    /// Try to claim `period` of a job for this machine.
    func claim(jobID: UUID, jobName: String, period: String, at date: Date) async -> SharedJobClaimResult
}

// MARK: - In-memory store (tests)

/// A store in one process, for tests: two schedulers sharing one instance race
/// exactly like two machines sharing one remote. `machine` names the claimant,
/// so give each racer its own `InMemorySharedJobStore.Handle`.
public actor InMemorySharedJobStore {
    private var definitions: [JobConfig] = []
    private var runs: [String: SharedJobRun] = [:]
    /// Set to `false` to simulate a machine that can't reach the remote.
    public var reachable = true

    public init(definitions: [JobConfig] = []) {
        self.definitions = definitions.map(SharedJobsDocument.normalize)
    }

    public func setReachable(_ value: Bool) { reachable = value }

    public var claimCount: Int { runs.count }

    /// A per-machine view of this store.
    public nonisolated func handle(machine: String, operatorName: String = "tester") -> Handle {
        Handle(store: self, machine: machine, operatorName: operatorName)
    }

    func snapshot() throws -> SharedJobsSnapshot {
        guard reachable else { throw SharedJobStoreError.unreachable("in-memory store offline") }
        return SharedJobsSnapshot(definitions: definitions, runs: Array(runs.values))
    }

    func apply(_ change: ([JobConfig]) throws -> [JobConfig]) throws -> [JobConfig] {
        guard reachable else { throw SharedJobStoreError.unreachable("in-memory store offline") }
        definitions = try change(definitions).map(SharedJobsDocument.normalize)
        return definitions
    }

    func claim(_ run: SharedJobRun) -> SharedJobClaimResult {
        guard reachable else { return .unreachable("in-memory store offline") }
        let key = run.jobID.uuidString + "/" + run.period
        if let holder = runs[key] { return .lost(holder) }
        runs[key] = run
        return .won(run)
    }

    public struct Handle: SharedJobStore {
        let store: InMemorySharedJobStore
        let machine: String
        let operatorName: String

        public func load() async throws -> SharedJobsSnapshot { try await store.snapshot() }
        public func loadLocal() async throws -> SharedJobsSnapshot { try await store.snapshot() }
        public func update(_ change: @escaping @Sendable ([JobConfig]) throws -> [JobConfig]) async throws -> [JobConfig] {
            try await store.apply(change)
        }
        public func claim(jobID: UUID, jobName: String, period: String, at date: Date) async -> SharedJobClaimResult {
            await store.claim(SharedJobRun(
                jobID: jobID, period: period, machine: machine, operatorName: operatorName, claimedAt: date))
        }
    }
}

// MARK: - Git store

/// Shared jobs in a git remote (ADR 0036).
///
/// - Definitions are `jobs.json` in the tree of the commit at `refs/crow/jobs`.
///   `update` pushes a child commit with `--force-with-lease=refs/crow/jobs:<sha
///   it read>`, so a machine that lost a race re-reads and re-applies.
/// - Claiming period P of job J creates `refs/crow/runs/<J>/<P>` with
///   `--force-with-lease=<ref>:` (empty: the ref must not exist). The server
///   checks the old value under its ref lock, so of two machines pushing at
///   once exactly one succeeds. The claim commit has no parent and an empty
///   tree; its message carries the `SharedJobRun` trailers.
/// - `load` fetches `refs/crow/*` into `refs/crow-remote/*` in the local clone,
///   which is also the offline cache `loadLocal` reads.
///
/// Every push passes `--no-verify` (the clone's pre-push hooks are for code, not
/// for these refs) and git runs with `GIT_TERMINAL_PROMPT=0` and a timeout, so a
/// credential prompt or a dead network can't hang the scheduler.
public actor GitSharedJobStore: SharedJobStore {
    public let repoPath: String
    public let remote: String
    private let machine: String
    private let timeout: TimeInterval
    /// Claim refs kept per job; older ones are pruned by the machine that wins
    /// a newer claim.
    private let keepRunsPerJob: Int
    private var cachedOperatorName: String?

    public init(
        repoPath: String,
        remote: String = "origin",
        machine: String = SharedJobIdentity.machineName(),
        timeout: TimeInterval = 60,
        keepRunsPerJob: Int = 30
    ) {
        self.repoPath = repoPath
        self.remote = remote
        self.machine = machine
        self.timeout = timeout
        self.keepRunsPerJob = keepRunsPerJob
    }

    // MARK: Read

    public func load() async throws -> SharedJobsSnapshot {
        try ensureRepo()
        try await fetch()
        return try await loadLocal()
    }

    public func loadLocal() async throws -> SharedJobsSnapshot {
        try ensureRepo()
        let definitionsSHA = try await resolve(SharedJobRefs.mirror(of: SharedJobRefs.definitions))
        var definitions: [JobConfig] = []
        if let definitionsSHA { definitions = try await readDefinitions(commit: definitionsSHA) }
        return SharedJobsSnapshot(definitions: definitions, runs: try await readRuns())
    }

    // MARK: Write

    public func update(_ change: @escaping @Sendable ([JobConfig]) throws -> [JobConfig]) async throws -> [JobConfig] {
        try ensureRepo()
        let mirror = SharedJobRefs.mirror(of: SharedJobRefs.definitions)
        for _ in 0..<5 {
            try await fetch()
            let base = try await resolve(mirror)
            var current: [JobConfig] = []
            if let base { current = try await readDefinitions(commit: base) }
            let next = try change(current).map(SharedJobsDocument.normalize)
            let data = try SharedJobsDocument.encode(next)
            if try data == SharedJobsDocument.encode(current) { return current }

            let blob = try await gitOK(["hash-object", "-w", "--stdin"], stdin: data)
            let tree = try await gitOK(
                ["mktree"], stdin: Data("100644 blob \(blob)\t\(SharedJobRefs.definitionsFile)\n".utf8))
            var commitArgs = ["commit-tree", tree, "-m", "crow: update shared jobs"]
            if let base { commitArgs += ["-p", base] }
            let commit = try await gitOK(commitArgs)

            let push = try await git([
                "push", "--porcelain", "--no-verify",
                "--force-with-lease=\(SharedJobRefs.definitions):\(base ?? "")",
                remote, "\(commit):\(SharedJobRefs.definitions)",
            ])
            if push.ok {
                _ = try? await git(["update-ref", mirror, commit])
                return next
            }
            // Rejected: another machine published between our fetch and push.
            // Anything else (no network, no permission) is not worth retrying.
            guard push.wasRejected else { throw SharedJobStoreError.unreachable(push.message) }
        }
        throw SharedJobStoreError.conflict("gave up after 5 tries")
    }

    public func claim(jobID: UUID, jobName: String, period: String, at date: Date) async -> SharedJobClaimResult {
        let ref = SharedJobRefs.run(jobID: jobID, period: period)
        let mirror = SharedJobRefs.mirror(of: ref)
        do {
            try ensureRepo()
            let run = SharedJobRun(
                jobID: jobID, period: period, machine: machine,
                operatorName: await operatorName(), claimedAt: date)
            let emptyTree = try await gitOK(["mktree"], stdin: Data())
            let commit = try await gitOK(["commit-tree", emptyTree, "-m", run.commitMessage(jobName: jobName)])
            let push = try await git([
                "push", "--porcelain", "--no-verify", "--force-with-lease=\(ref):", remote, "\(commit):\(ref)",
            ])
            if push.ok {
                _ = try? await git(["update-ref", mirror, commit])
                await pruneRuns(jobID: jobID)
                return .won(run)
            }
            // Rejected, or the reply was lost. Ask the remote who holds the ref.
            let listing = try await git(["ls-remote", remote, ref])
            guard listing.ok else { return .unreachable(push.message) }
            guard let holder = listing.stdout.split(whereSeparator: \.isWhitespace).first.map(String.init) else {
                // Nobody holds it, yet the push failed: the host refused the ref.
                return .unreachable("push refused: \(push.message)")
            }
            if holder == commit {
                // Our push landed; only the reply went missing.
                _ = try? await git(["update-ref", mirror, commit])
                return .won(run)
            }
            _ = try? await git(["fetch", "--quiet", "--no-tags", remote, "+\(ref):\(mirror)"])
            let message = try? await gitOK(["log", "-1", "--format=%B", mirror])
            return .lost(message.flatMap { SharedJobRun.parse(commitMessage: $0) })
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    // MARK: Helpers

    private func ensureRepo() throws {
        guard FileManager.default.fileExists(atPath: (repoPath as NSString).appendingPathComponent(".git")) else {
            throw SharedJobStoreError.repoMissing(repoPath)
        }
    }

    /// Mirror `refs/crow/*` from the remote. `--prune` drops claims another
    /// machine pruned. A glob refspec matches nothing without error on a remote
    /// that has no shared jobs yet.
    private func fetch() async throws {
        let result = try await git([
            "fetch", "--quiet", "--prune", "--no-tags", remote,
            "+refs/crow/*:\(SharedJobRefs.localMirrorPrefix)*",
        ])
        guard result.ok else { throw SharedJobStoreError.unreachable(result.message) }
    }

    private func resolve(_ ref: String) async throws -> String? {
        let result = try await git(["rev-parse", "--verify", "--quiet", ref + "^{commit}"])
        return result.ok ? result.trimmed : nil
    }

    private func readDefinitions(commit: String) async throws -> [JobConfig] {
        let result = try await git(["cat-file", "blob", "\(commit):\(SharedJobRefs.definitionsFile)"])
        guard result.ok else { throw SharedJobStoreError.invalidDocument(result.message) }
        do {
            return try SharedJobsDocument.decode(result.stdoutData)
        } catch {
            throw SharedJobStoreError.invalidDocument(error.localizedDescription)
        }
    }

    /// Every mirrored claim, read from the claim commits' messages.
    private func readRuns() async throws -> [SharedJobRun] {
        let prefix = SharedJobRefs.localMirrorPrefix + "runs/"
        let result = try await git(["for-each-ref", "--format=%(refname)%00%(contents)%00", prefix])
        guard result.ok else { return [] }
        let fields = result.stdout.components(separatedBy: "\0")
        var runs: [SharedJobRun] = []
        var index = 0
        while index + 1 < fields.count {
            let ref = fields[index].trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = SharedJobRefs.parseRun(ref),
               let run = SharedJobRun.parse(commitMessage: fields[index + 1]),
               run.jobID == parsed.jobID, run.period == parsed.period {
                runs.append(run)
            }
            index += 2
        }
        return runs
    }

    /// Delete a job's claim refs beyond the newest `keepRunsPerJob`.
    /// Best-effort: a failed delete is retried by the next winning claim.
    private func pruneRuns(jobID: UUID) async {
        guard let runs = try? await readRuns() else { return }
        let periods = runs.filter { $0.jobID == jobID }.map(\.period)
            .sorted { SharedJobPeriod.isOlder($0, than: $1) }
        guard periods.count > keepRunsPerJob else { return }
        let stale = periods.dropLast(keepRunsPerJob).map { SharedJobRefs.run(jobID: jobID, period: $0) }
        let push = try? await git(["push", "--porcelain", "--no-verify", remote] + stale.map { ":" + $0 })
        guard push?.ok == true else { return }
        for ref in stale { _ = try? await git(["update-ref", "-d", SharedJobRefs.mirror(of: ref)]) }
    }

    private func operatorName() async -> String {
        if let cachedOperatorName { return cachedOperatorName }
        let configured = (try? await git(["config", "--get", "user.name"]))
            .flatMap { $0.ok ? $0.trimmed : nil }
            .flatMap { $0.isEmpty ? nil : $0 }
        let name = configured ?? NSUserName()
        cachedOperatorName = name
        return name
    }

    private func gitOK(_ args: [String], stdin: Data? = nil) async throws -> String {
        let result = try await git(args, stdin: stdin)
        guard result.ok else {
            throw SharedJobStoreError.unreachable("git \(args.first ?? "") failed: \(result.message)")
        }
        return result.trimmed
    }

    private func git(_ args: [String], stdin: Data? = nil) async throws -> GitResult {
        try await GitResult.run(["git", "-C", repoPath] + args, stdin: stdin, timeout: timeout)
    }
}

/// Who claims a period: this machine's host name. The operator's name comes
/// from the shared clone's git `user.name`.
public enum SharedJobIdentity {
    public static func machineName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return "unknown-host" }
        let name = String(cString: buffer)
        let trimmed = name.hasSuffix(".local") ? String(name.dropLast(".local".count)) : name
        return trimmed.isEmpty ? "unknown-host" : trimmed
    }
}

/// One git invocation's outcome. Non-zero exits are values, not throws, so a
/// caller can tell a rejected push from a dead network.
struct GitResult: Sendable {
    let status: Int32
    let stdoutData: Data
    let stderr: String

    var ok: Bool { status == 0 }
    var stdout: String { String(data: stdoutData, encoding: .utf8) ?? "" }
    var trimmed: String { stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// stderr, else stdout: what to show when a command failed.
    var message: String {
        let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return err.isEmpty ? trimmed : err
    }
    /// A `--porcelain` push the remote answered with a refusal (`!` line), as
    /// opposed to one that never reached it.
    var wasRejected: Bool {
        stdout.split(separator: "\n").contains { $0.hasPrefix("!") }
    }

    /// Run a command with optional stdin, a timeout, and no terminal prompts.
    static func run(_ args: [String], stdin: Data?, timeout: TimeInterval) async throws -> GitResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = args
        process.environment = ShellEnvironment.shared.merging([
            "GIT_TERMINAL_PROMPT": "0",
            // Claim and definition commits need an identity even on a machine
            // with no git user configured; the operator is in the trailers.
            "GIT_AUTHOR_NAME": "Crow",
            "GIT_AUTHOR_EMAIL": "crow@localhost",
            "GIT_COMMITTER_NAME": "Crow",
            "GIT_COMMITTER_EMAIL": "crow@localhost",
        ])
        let out = Pipe(), err = Pipe(), input = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = stdin == nil ? FileHandle.nullDevice : input

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<GitResult, Error>) in
            DispatchQueue.global().async {
                do {
                    try process.run()
                } catch {
                    cont.resume(throwing: error)
                    return
                }
                let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                if let stdin {
                    // The throwing write: a git that exits early gives EPIPE,
                    // not an Objective-C exception.
                    try? input.fileHandleForWriting.write(contentsOf: stdin)
                    try? input.fileHandleForWriting.close()
                }
                // Drain both pipes concurrently so neither fills and blocks git.
                let errBox = DataBox()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    errBox.data = err.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                process.waitUntilExit()
                killer.cancel()
                cont.resume(returning: GitResult(
                    status: process.terminationStatus,
                    stdoutData: outData,
                    stderr: String(data: errBox.data, encoding: .utf8) ?? ""))
            }
        }
    }
}

/// Holds stderr while it drains on another queue; the `DispatchGroup` wait
/// orders the write before the read.
private final class DataBox: @unchecked Sendable {
    var data = Data()
}
