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

    /// A job's most recent claim: "last run by X at T".
    public func lastRun(for jobID: UUID) -> SharedJobRun? {
        runs.filter { $0.jobID == jobID }.max { ($0.claimedAt, $0.period) < ($1.claimedAt, $1.period) }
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
    case refused(String)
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
        case .refused(let message):
            "The git host refused Crow's shared jobs ref. Shared jobs need a remote that accepts refs under refs/crow/*: \(message)"
        case .invalidDocument(let message):
            "The shared jobs file couldn't be read: \(message)"
        }
    }
}

/// A shared fresh-Manager job's saved state (#1709): the files of its last
/// saved `$CROW_JOB_STATE_DIR`, and the version they were saved as. A save
/// names the version it started from, so it can't overwrite a newer one.
public struct SharedJobState: Sendable, Equatable {
    /// Opaque: the state commit's sha in the git store.
    public var version: String
    public var files: [String: Data]

    public init(version: String, files: [String: Data]) {
        self.version = version
        self.files = files
    }
}

/// Where shared definitions and claims live. Every method is safe to call from
/// two machines at once: `update`, `claim` and `saveState` are compare-and-swap.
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
    /// Where this store lives, for operators to compare across machines (the
    /// git remote's URL without credentials). `nil` when unknown.
    func remoteDescription() async -> String?
    /// Fetch a job's saved state, or `nil` when it has none yet (#1709).
    func loadState(jobID: UUID) async throws -> SharedJobState?
    /// Save `files` as a job's state if its saved version is still
    /// `expected` (`nil`: nothing saved yet). Never retried over a newer
    /// version: that throws `.conflict`. Returns the version saved.
    func saveState(jobID: UUID, jobName: String, files: [String: Data], expected: String?) async throws -> String
}

// MARK: - In-memory store (tests)

/// A store in one process, for tests: two schedulers sharing one instance race
/// exactly like two machines sharing one remote. `machine` names the claimant,
/// so give each racer its own `InMemorySharedJobStore.Handle`.
public actor InMemorySharedJobStore {
    private var definitions: [JobConfig] = []
    private var runs: [String: SharedJobRun] = [:]
    private var states: [UUID: SharedJobState] = [:]
    private var stateSaves = 0
    /// Set to `false` to simulate a machine that can't reach the remote.
    public var reachable = true

    public init(definitions: [JobConfig] = []) {
        self.definitions = definitions.map(SharedJobsDocument.normalize)
    }

    public func setReachable(_ value: Bool) { reachable = value }

    public var claimCount: Int { runs.count }

    /// How many state saves landed.
    public var stateSaveCount: Int { stateSaves }

    /// A job's saved state, for tests to inspect or seed.
    public func state(for jobID: UUID) -> SharedJobState? { states[jobID] }

    public func seedState(jobID: UUID, files: [String: Data]) {
        stateSaves += 1
        states[jobID] = SharedJobState(version: "v\(stateSaves)", files: files)
    }

    /// A per-machine view of this store.
    public nonisolated func handle(machine: String, operatorName: String = "tester") -> Handle {
        Handle(store: self, machine: machine, operatorName: operatorName)
    }

    func snapshot() throws -> SharedJobsSnapshot {
        guard reachable else { throw SharedJobStoreError.unreachable("in-memory store offline") }
        return SharedJobsSnapshot(definitions: definitions, runs: Array(runs.values))
    }

    func apply(
        _ change: ([JobConfig]) throws -> [JobConfig], by editor: String, on machine: String
    ) throws -> [JobConfig] {
        guard reachable else { throw SharedJobStoreError.unreachable("in-memory store offline") }
        definitions = SharedJobsDocument.publish(
            try change(definitions), over: definitions, by: editor, on: machine, at: Date())
        return definitions
    }

    func claim(_ run: SharedJobRun) -> SharedJobClaimResult {
        guard reachable else { return .unreachable("in-memory store offline") }
        let key = run.jobID.uuidString + "/" + run.period
        if let holder = runs[key] { return .lost(holder) }
        runs[key] = run
        return .won(run)
    }

    func loadState(jobID: UUID) throws -> SharedJobState? {
        guard reachable else { throw SharedJobStoreError.unreachable("in-memory store offline") }
        return states[jobID]
    }

    func saveState(jobID: UUID, files: [String: Data], expected: String?) throws -> String {
        guard reachable else { throw SharedJobStoreError.unreachable("in-memory store offline") }
        try JobStateFiles.validate(files)
        guard states[jobID]?.version == expected else {
            throw SharedJobStoreError.conflict("the job's state was saved by another run since this one restored it")
        }
        if let current = states[jobID], current.files == files { return current.version }
        stateSaves += 1
        let saved = SharedJobState(version: "v\(stateSaves)", files: files)
        states[jobID] = saved
        return saved.version
    }

    public struct Handle: SharedJobStore {
        let store: InMemorySharedJobStore
        let machine: String
        let operatorName: String

        public func load() async throws -> SharedJobsSnapshot { try await store.snapshot() }
        public func loadLocal() async throws -> SharedJobsSnapshot { try await store.snapshot() }
        public func update(_ change: @escaping @Sendable ([JobConfig]) throws -> [JobConfig]) async throws -> [JobConfig] {
            try await store.apply(change, by: operatorName, on: machine)
        }
        public func claim(jobID: UUID, jobName: String, period: String, at date: Date) async -> SharedJobClaimResult {
            await store.claim(SharedJobRun(
                jobID: jobID, period: period, machine: machine, operatorName: operatorName, claimedAt: date))
        }
        public func remoteDescription() async -> String? { "memory" }
        public func loadState(jobID: UUID) async throws -> SharedJobState? {
            try await store.loadState(jobID: jobID)
        }
        public func saveState(
            jobID: UUID, jobName: String, files: [String: Data], expected: String?
        ) async throws -> String {
            try await store.saveState(jobID: jobID, files: files, expected: expected)
        }
    }
}

// MARK: - Git store

/// Shared jobs in a git remote (ADR 0036).
///
/// - Definitions are `jobs.json` in the tree of the commit at `refs/crow/jobs`.
///   `update` pushes a child commit with `--force-with-lease=refs/crow/jobs:<sha
///   it read>`, so a machine that lost a race re-reads and re-applies. The
///   commit is authored by the operator and names the jobs it changed, so
///   `git log refs/crow/jobs` is the edit history.
/// - Claiming period P of job J creates `refs/crow/runs/<J>/<P>` with
///   `--force-with-lease=<ref>:` (empty: the ref must not exist). The server
///   checks the old value under its ref lock, so of two machines pushing at
///   once exactly one succeeds. The claim commit has no parent and an empty
///   tree; its message carries the `SharedJobRun` trailers.
/// - `load` fetches `refs/crow/*` into `refs/crow-remote/*` in the local clone,
///   which is also the offline cache `loadLocal` reads.
/// - A shared fresh-Manager job's state (#1709) is the tree of the commit at
///   `refs/crow/state/<J>`. A save pushes a child commit with
///   `--force-with-lease=<ref>:<the version the run restored>`, so of two runs
///   that restored the same version only the first save lands.
///
/// Every push passes `--no-verify` (the clone's pre-push hooks are for code, not
/// for these refs) and git runs with `GIT_TERMINAL_PROMPT=0`. An `update` or a
/// `claim` finishes within `operationBudget` whatever the network does, so a
/// credential prompt or a dead host can't hang the scheduler or outlast the
/// CLI's wait.
public actor GitSharedJobStore: SharedJobStore {
    public let repoPath: String
    public let remote: String
    private let machine: String
    /// The longest any single git command may run.
    private let timeout: TimeInterval
    /// The longest a whole `update` or `claim` may take, retries included.
    private let operationBudget: TimeInterval
    /// Claim refs kept per job; older ones are pruned by the machine that wins
    /// a newer claim.
    private let keepRunsPerJob: Int
    private var cachedIdentity: (name: String, email: String?)?
    /// Stamps edits and ages claims. Injectable so a test can publish a job
    /// whose periods began in the past.
    private let now: @Sendable () -> Date

    public init(
        repoPath: String,
        remote: String = "origin",
        machine: String = SharedJobIdentity.machineName(),
        timeout: TimeInterval = 30,
        operationBudget: TimeInterval = 40,
        keepRunsPerJob: Int = 30,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.repoPath = repoPath
        self.remote = remote
        self.machine = machine
        self.timeout = timeout
        self.operationBudget = operationBudget
        self.keepRunsPerJob = keepRunsPerJob
        self.now = now
    }

    // MARK: Read

    public func load() async throws -> SharedJobsSnapshot {
        try ensureRepo()
        try await fetch(by: Date().addingTimeInterval(operationBudget))
        return try await loadLocal()
    }

    public func loadLocal() async throws -> SharedJobsSnapshot {
        try ensureRepo()
        let definitionsSHA = try await resolve(SharedJobRefs.mirror(of: SharedJobRefs.definitions))
        var definitions: [JobConfig] = []
        if let definitionsSHA { definitions = try await readDefinitions(commit: definitionsSHA) }
        return SharedJobsSnapshot(definitions: definitions, runs: try await readRuns())
    }

    public func remoteDescription() async -> String? {
        guard let result = try? await git(["remote", "get-url", remote]), result.ok else { return nil }
        return Self.withoutCredentials(result.trimmed)
    }

    // MARK: Write

    public func update(_ change: @escaping @Sendable ([JobConfig]) throws -> [JobConfig]) async throws -> [JobConfig] {
        try ensureRepo()
        let deadline = Date().addingTimeInterval(operationBudget)
        let mirror = SharedJobRefs.mirror(of: SharedJobRefs.definitions)
        let identity = await operatorIdentity()
        for _ in 0..<5 {
            try await fetch(by: deadline)
            let base = try await resolve(mirror)
            var current: [JobConfig] = []
            if let base { current = try await readDefinitions(commit: base) }
            let next = SharedJobsDocument.publish(
                try change(current), over: current, by: identity.name, on: machine, at: now())
            let data = try SharedJobsDocument.encode(next)
            if try data == SharedJobsDocument.encode(current) { return current }

            let blob = try await gitOK(["hash-object", "-w", "--stdin"], stdin: data, by: deadline)
            let tree = try await gitOK(
                ["mktree"], stdin: Data("100644 blob \(blob)\t\(SharedJobRefs.definitionsFile)\n".utf8), by: deadline)
            var commitArgs = ["commit-tree", tree, "-m", Self.editMessage(next, over: current, by: identity.name, on: machine)]
            if let base { commitArgs += ["-p", base] }
            var author = ["GIT_AUTHOR_NAME": identity.name]
            if let email = identity.email { author["GIT_AUTHOR_EMAIL"] = email }
            let commit = try await gitOK(commitArgs, by: deadline, environment: author)

            let push = try await git([
                "push", "--porcelain", "--no-verify",
                "--force-with-lease=\(SharedJobRefs.definitions):\(base ?? "")",
                remote, "\(commit):\(SharedJobRefs.definitions)",
            ], by: deadline)
            if push.ok {
                _ = try? await git(["update-ref", mirror, commit])
                return next
            }
            // No ref status at all: the push never reached the host.
            guard let rejection = push.rejection else { throw SharedJobStoreError.unreachable(push.message) }
            // The host answered no. A machine that published first moved the
            // ref (a lost race: re-read and re-apply). If the ref didn't move,
            // the host refused it (a hook or a ref rule), and retrying can't help.
            try await fetch(by: deadline)
            if try await resolve(mirror) == base {
                throw SharedJobStoreError.refused(Self.refusalMessage(rejection, push))
            }
        }
        throw SharedJobStoreError.conflict("gave up after 5 tries")
    }

    public func claim(jobID: UUID, jobName: String, period: String, at date: Date) async -> SharedJobClaimResult {
        let ref = SharedJobRefs.run(jobID: jobID, period: period)
        let mirror = SharedJobRefs.mirror(of: ref)
        let deadline = Date().addingTimeInterval(operationBudget)
        do {
            try ensureRepo()
            let run = SharedJobRun(
                jobID: jobID, period: period, machine: machine,
                operatorName: await operatorIdentity().name, claimedAt: date)
            let emptyTree = try await gitOK(["mktree"], stdin: Data(), by: deadline)
            let commit = try await gitOK(
                ["commit-tree", emptyTree, "-m", run.commitMessage(jobName: jobName)], by: deadline)
            let push = try await git([
                "push", "--porcelain", "--no-verify", "--force-with-lease=\(ref):", remote, "\(commit):\(ref)",
            ], by: deadline)
            if push.ok {
                _ = try? await git(["update-ref", mirror, commit])
                await pruneRuns(jobID: jobID, justWon: period, by: deadline)
                return .won(run)
            }
            // Rejected, or the reply was lost. Ask the remote who holds the ref.
            let listing = try await git(["ls-remote", remote, ref], by: deadline)
            guard listing.ok else { return .unreachable(push.message) }
            guard let holder = listing.stdout.split(whereSeparator: \.isWhitespace).first.map(String.init) else {
                // Nobody holds it, yet the push failed: the host refused the ref.
                let reason = push.rejection.map { Self.refusalMessage($0, push) } ?? push.message
                return .unreachable(SharedJobStoreError.refused(reason).localizedDescription)
            }
            if holder == commit {
                // Our push landed; only the reply went missing.
                _ = try? await git(["update-ref", mirror, commit])
                return .won(run)
            }
            _ = try? await git(["fetch", "--quiet", "--no-tags", remote, "+\(ref):\(mirror)"], by: deadline)
            let message = try? await gitOK(["log", "-1", "--format=%B", mirror], by: deadline)
            return .lost(message.flatMap { SharedJobRun.parse(commitMessage: $0) })
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    // MARK: Job state (#1709)

    /// The job's state commit at `refs/crow/state/<J>`, fetched first. Its
    /// tree is the run directory: plain files only, every one within
    /// `JobStateFiles`' caps, sizes checked before any content is read.
    public func loadState(jobID: UUID) async throws -> SharedJobState? {
        try ensureRepo()
        let deadline = Date().addingTimeInterval(operationBudget)
        try await fetch(by: deadline)
        guard let commit = try await resolve(SharedJobRefs.mirror(of: SharedJobRefs.state(jobID: jobID))) else {
            return nil
        }
        return SharedJobState(version: commit, files: try await readStateTree(commit: commit, by: deadline))
    }

    /// Publish `files` as a child of `expected` with
    /// `--force-with-lease=refs/crow/state/<J>:<expected>` (empty: the ref
    /// must not exist yet). A lost lease is a conflict, never retried: the
    /// newer state, saved by another run, stays. Files identical to
    /// `expected`'s push nothing.
    public func saveState(
        jobID: UUID, jobName: String, files: [String: Data], expected: String?
    ) async throws -> String {
        try ensureRepo()
        try JobStateFiles.validate(files)
        let deadline = Date().addingTimeInterval(operationBudget)
        let ref = SharedJobRefs.state(jobID: jobID)
        let mirror = SharedJobRefs.mirror(of: ref)
        let tree = try await writeStateTree(files, by: deadline)
        if let expected, try await gitOK(["rev-parse", expected + "^{tree}"], by: deadline) == tree {
            return expected
        }
        let identity = await operatorIdentity()
        var args = ["commit-tree", tree, "-m", "crow: \(identity.name) on \(machine) saved the state of \(jobName)"]
        if let expected { args += ["-p", expected] }
        let commit = try await gitOK(args, by: deadline)
        let push = try await git([
            "push", "--porcelain", "--no-verify", "--force-with-lease=\(ref):\(expected ?? "")",
            remote, "\(commit):\(ref)",
        ], by: deadline)
        if push.ok {
            _ = try? await git(["update-ref", mirror, commit])
            return commit
        }
        guard let rejection = push.rejection else { throw SharedJobStoreError.unreachable(push.message) }
        // Moved: another run saved first. Didn't move: the host refused the ref.
        try await fetch(by: deadline)
        if try await resolve(mirror) != expected {
            throw SharedJobStoreError.conflict("the job's state was saved by another run since this one restored it")
        }
        throw SharedJobStoreError.refused(Self.refusalMessage(rejection, push))
    }

    private func readStateTree(commit: String, by deadline: Date) async throws -> [String: Data] {
        let listing = try await git(["ls-tree", "-r", "-l", "-z", "--full-tree", commit], by: deadline)
        guard listing.ok else { throw SharedJobStoreError.invalidDocument(listing.message) }
        var files: [String: Data] = [:]
        var total = 0
        for entry in listing.stdoutData.split(separator: 0) {
            // `<mode> SP <type> SP <sha> SP+ <size> TAB <path>`
            guard let line = String(data: Data(entry), encoding: .utf8), let tab = line.firstIndex(of: "\t") else {
                throw SharedJobStoreError.invalidDocument("an unreadable entry in the job state's tree")
            }
            let meta = line[..<tab].split(separator: " ")
            let path = String(line[line.index(after: tab)...])
            guard meta.count == 4, meta[1] == "blob", meta[0] == "100644" || meta[0] == "100755",
                  let size = Int(meta[3]) else {
                throw JobStateError.notAFile(path)
            }
            guard JobStateFiles.isSafePath(path) else { throw JobStateError.unsafePath(path) }
            guard size <= JobStateFiles.maxFileBytes else { throw JobStateError.fileTooLarge(path: path, bytes: size) }
            guard files.count < JobStateFiles.maxFiles else { throw JobStateError.tooManyFiles(files.count + 1) }
            total += size
            guard total <= JobStateFiles.maxTotalBytes else { throw JobStateError.tooLarge(bytes: total) }
            let blob = try await git(["cat-file", "blob", String(meta[2])], by: deadline)
            guard blob.ok else { throw SharedJobStoreError.invalidDocument(blob.message) }
            files[path] = blob.stdoutData
        }
        try JobStateFiles.validate(files)
        return files
    }

    /// Write `files` as a tree: each blob, then each directory's tree,
    /// deepest first. Blobs skip clean/smudge filters, so the bytes saved are
    /// the bytes on disk.
    private func writeStateTree(_ files: [String: Data], by deadline: Date) async throws -> String {
        var blobs: [String: String] = [:]
        for (path, data) in files {
            blobs[path] = try await gitOK(["hash-object", "-w", "--no-filters", "--stdin"], stdin: data, by: deadline)
        }
        return try await writeTree(prefix: "", blobs: blobs, by: deadline)
    }

    private func writeTree(prefix: String, blobs: [String: String], by deadline: Date) async throws -> String {
        var input = Data()
        var directories: Set<String> = []
        for (path, sha) in blobs where path.hasPrefix(prefix) {
            let rest = path.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/") {
                directories.insert(String(rest[..<slash]))
            } else {
                input.append(Data("100644 blob \(sha)\t\(rest)".utf8))
                input.append(0)
            }
        }
        for directory in directories.sorted() {
            let sha = try await writeTree(prefix: prefix + directory + "/", blobs: blobs, by: deadline)
            input.append(Data("040000 tree \(sha)\t\(directory)".utf8))
            input.append(0)
        }
        return try await gitOK(["mktree", "-z"], stdin: input, by: deadline)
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
    private func fetch(by deadline: Date) async throws {
        let result = try await git([
            "fetch", "--quiet", "--prune", "--no-tags", remote,
            "+refs/crow/*:\(SharedJobRefs.localMirrorPrefix)*",
        ], by: deadline)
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

    /// Delete the job's claim refs that `SharedJobRun.prunable` allows: never
    /// the one just won, and none of the newest `keepRunsPerJob` by claim time.
    /// Best-effort: a failed delete is retried by the next winning claim.
    private func pruneRuns(jobID: UUID, justWon: String, by deadline: Date) async {
        guard let runs = try? await readRuns() else { return }
        let periods = SharedJobRun.prunable(
            runs.filter { $0.jobID == jobID }, keep: keepRunsPerJob, justWon: justWon, now: now())
        guard !periods.isEmpty else { return }
        let stale = periods.map { SharedJobRefs.run(jobID: jobID, period: $0) }
        let push = try? await git(["push", "--porcelain", "--no-verify", remote] + stale.map { ":" + $0 }, by: deadline)
        guard push?.ok == true else { return }
        for ref in stale { _ = try? await git(["update-ref", "-d", SharedJobRefs.mirror(of: ref)]) }
    }

    /// The operator as the shared clone's git config names them: `user.name`
    /// (else the login name) and `user.email` when set.
    private func operatorIdentity() async -> (name: String, email: String?) {
        if let cachedIdentity { return cachedIdentity }
        func config(_ key: String) async -> String? {
            guard let result = try? await git(["config", "--get", key]), result.ok, !result.trimmed.isEmpty else {
                return nil
            }
            return result.trimmed
        }
        let identity = (name: await config("user.name") ?? NSUserName(), email: await config("user.email"))
        cachedIdentity = identity
        return identity
    }

    /// The definitions commit's message: who edited, where, and which jobs.
    static func editMessage(_ next: [JobConfig], over previous: [JobConfig], by editor: String, on machine: String) -> String {
        let old = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let changed = next.filter { old[$0.id] != $0 }.map(\.name)
        let removed = previous.filter { job in !next.contains { $0.id == job.id } }.map(\.name)
        var lines = ["crow: \(editor) on \(machine) edited shared jobs", ""]
        if !changed.isEmpty { lines.append("Changed: " + changed.joined(separator: ", ")) }
        if !removed.isEmpty { lines.append("Removed: " + removed.joined(separator: ", ")) }
        return lines.joined(separator: "\n")
    }

    static func refusalMessage(_ rejection: String, _ push: GitResult) -> String {
        let detail = push.stderr
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("remote:") }
            .joined(separator: " ")
        return detail.isEmpty ? rejection : rejection + " " + detail
    }

    /// A remote URL with any `user:token@` removed, safe to show and log.
    static func withoutCredentials(_ url: String) -> String {
        guard let scheme = url.range(of: "://"), let at = url[scheme.upperBound...].firstIndex(of: "@") else {
            return url
        }
        // Only an `@` before the path is userinfo; one later is part of the path.
        let inAuthority = url[scheme.upperBound...].firstIndex(of: "/").map { $0 > at } ?? true
        return inAuthority ? String(url[..<scheme.upperBound]) + url[url.index(after: at)...] : url
    }

    private func gitOK(
        _ args: [String], stdin: Data? = nil, by deadline: Date? = nil, environment: [String: String] = [:]
    ) async throws -> String {
        let result = try await git(args, stdin: stdin, by: deadline, environment: environment)
        guard result.ok else {
            throw SharedJobStoreError.unreachable("git \(args.first ?? "") failed: \(result.message)")
        }
        return result.trimmed
    }

    /// Run git in the clone. With a `deadline`, the command gets whatever time
    /// is left of it (at most `timeout`), and none at all once it has passed.
    private func git(
        _ args: [String], stdin: Data? = nil, by deadline: Date? = nil, environment: [String: String] = [:]
    ) async throws -> GitResult {
        var limit = timeout
        if let deadline {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else {
                throw SharedJobStoreError.unreachable("gave up after \(Int(operationBudget)) s")
            }
            limit = min(limit, left)
        }
        return try await GitResult.run(
            ["git", "-C", repoPath] + args, stdin: stdin, timeout: limit, environment: environment)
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
    /// The status of a ref a `--porcelain` push couldn't update (its `!` line,
    /// e.g. `[rejected] (stale info)` or `[remote rejected] (hook declined)`),
    /// or `nil` when no ref was refused, including a push that never reached
    /// the host.
    var rejection: String? {
        guard let line = stdout.split(separator: "\n").first(where: { $0.hasPrefix("!") }) else { return nil }
        let status = line.split(separator: "\t").last.map(String.init) ?? String(line)
        return status.trimmingCharacters(in: .whitespaces)
    }

    /// Run a command with optional stdin, a timeout, and no terminal prompts.
    /// `environment` overrides the defaults, e.g. a commit's author.
    static func run(
        _ args: [String], stdin: Data?, timeout: TimeInterval, environment: [String: String] = [:]
    ) async throws -> GitResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = args
        process.environment = ShellEnvironment.shared.merging([
            "GIT_TERMINAL_PROMPT": "0",
            // Claim and definition commits need an identity even on a machine
            // with no git user configured. A claim names the operator in its
            // trailers; a definitions commit overrides the author with them.
            "GIT_AUTHOR_NAME": "Crow",
            "GIT_AUTHOR_EMAIL": "crow@localhost",
            "GIT_COMMITTER_NAME": "Crow",
            "GIT_COMMITTER_EMAIL": "crow@localhost",
        ]).merging(environment) { _, override in override }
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
