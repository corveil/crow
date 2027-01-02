import CrowCore
import CrowIPC
import CrowPersistence
import CrowUpdate
import Foundation

/// Builds a newer Crow while this one keeps working, then hands over to the
/// supervisor that tries it (ADR 0056). Also going back to the build before.
///
/// Nothing but `update/` in the app-support folder changes until the handover:
/// not the clone Crow was built from, not the binary that is launched.
actor UpdateService {
    /// What it reaches outside itself. Tests replace it.
    struct Host: Sendable {
        var folder: UpdateFolder
        /// The running `crowd`, symlinks resolved.
        var program: String?
        /// The launched binary as it was when this `crowd` started.
        var launched: BaseBinary?
        var build: BuildInfo
        var state: StateLocation
        /// Set when the web UI comes from a folder, not from the build.
        var webDir: String?
        var configuration: String
        /// Runs a tool, appends its output to the build log, and returns its
        /// exit code and standard output.
        var run: @Sendable (_ command: [String], _ directory: URL?) async -> (code: Int32, output: String)
        var freeBytes: @Sendable (URL) -> Int64?
        var handOver: @Sendable (UpdateRecord) async -> Void
        var changed: @Sendable () async -> Void
    }

    static let repository = "https://github.com/corveil/crow.git"
    /// What a first build needs for the clone and its output, and a later one.
    static let firstBuildBytes: Int64 = 8 << 30
    static let nextBuildBytes: Int64 = 2 << 30

    private let host: Host
    /// The build under way.
    private var work: Task<Void, Never>?
    private var handingOver = false

    init(host: Host) { self.host = host }

    // MARK: - Starting one

    /// Starts an update to `main`, to `commit` on it, or to the build in
    /// `directory`, and returns its record. Building goes on after that.
    func start(commit: String? = nil, directory: String? = nil) throws -> UpdateRecord {
        try refuseWhileBusy()
        if let why = cannotUpdate() { throw UpdateError(why) }
        guard let program = host.program, let base = try base() else { throw UpdateError("Crow doesn't know its own path.") }
        if let commit, commit.range(of: "^[0-9a-f]{7,40}$", options: .regularExpression) == nil {
            throw UpdateError("A commit is 7 to 40 characters of its hash, in lower case.")
        }
        let running = StagedBuild(directory: (program as NSString).deletingLastPathComponent, info: host.build)
        let record = UpdateRecord(kind: .update, phase: .building, from: running, to: nil, base: base, state: host.state)
        try host.folder.save(record)
        try? FileManager.default.removeItem(at: host.folder.buildLog)
        work = Task {
            await self.build(record, commit: commit, directory: directory)
            self.work = nil
        }
        return record
    }

    /// Goes back to the build before this one. Needs no network and no build.
    func rollBack() async throws -> UpdateRecord {
        try refuseWhileBusy()
        if let why = cannotRollBack() { throw UpdateError(why) }
        let record = try host.folder.rollbackRecord()
        try host.folder.save(record)
        await handOver(record)
        return record
    }

    /// Returns once the build under way is done. For tests.
    func wait() async { await work?.value }

    private func refuseWhileBusy() throws {
        guard work == nil, !handingOver else { throw UpdateError("An update is already under way.") }
    }

    private func handOver(_ record: UpdateRecord) async {
        handingOver = true
        await host.changed()
        await host.handOver(record)
    }

    // MARK: - Whether it can

    private var isActiveBuild: Bool {
        guard let program = host.program else { return false }
        return host.folder.active()?.build.crowdPath == program
    }

    /// The binary that is launched, as an update records it.
    private func base() throws -> BaseBinary? { isActiveBuild ? host.folder.active()?.base : host.launched }

    private func cannotUpdate() -> String? {
        guard let program = host.program else { return "Crow doesn't know its own path." }
        if program.contains(".app/Contents/") {
            return "This is the Crow app from a release. Crow can't update that yet: download the new release."
        }
        if host.webDir != nil { return "crowd was started with --web-dir, so it doesn't show its own build's web UI." }
        return rebuiltByHand()
    }

    private func rebuiltByHand() -> String? {
        guard let base = try? base(), BaseBinary.read(base.path) == base else {
            return "Crow was rebuilt by hand since it started. Restart it first."
        }
        return nil
    }

    private func cannotRollBack() -> String? {
        do { _ = try host.folder.rollbackRecord() } catch { return error.localizedDescription }
        // Else the launched binary was rebuilt, and that one runs.
        guard isActiveBuild else { return "This build wasn't put in place by an update, so there is none to go back to." }
        return rebuiltByHand()
    }

    // MARK: - Building

    private func build(_ began: UpdateRecord, commit: String?, directory: String?) async {
        var record = began
        do {
            host.folder.prune()
            let snapshot = StateSnapshot(folder: host.folder.snapshot(record.id), state: host.state)
            let source = host.folder.source
            let hasBuilt = FileManager.default.fileExists(atPath: source.appendingPathComponent(".build").path)
            let needed = snapshot.size() * 2 + (directory != nil ? 1 << 30 : hasBuilt ? Self.nextBuildBytes : Self.firstBuildBytes)
            if let free = host.freeBytes(host.folder.root), free < needed {
                throw UpdateError("There isn't enough room: an update needs \(needed >> 30) GB free, and \(free >> 30) GB is.")
            }
            let output: String
            if let directory {
                output = URL(fileURLWithPath: directory).standardizedFileURL.path
            } else {
                output = try await compile(commit)
            }
            // Its own copy: the folder it was built in changes with the next one.
            let staged = try host.folder.keep(buildIn: output)
            guard staged.sha != record.from.sha || directory != nil else { throw UpdateError("Crow is already at \(staged.sha).") }
            try checkRuntimeBundle(staged, from: record.from)
            // So does the folder this one runs from, and going back needs it.
            if !isActiveBuild { record.from = try host.folder.keep(buildIn: record.from.directory) }
            guard record.from.sha == host.build.gitSha, rebuiltByHand() == nil else {
                throw UpdateError("Crow was rebuilt by hand since it started. Restart it first.")
            }
            record.to = staged
            try host.folder.advance(&record, to: .stopping)
            await handOver(record)
        } catch {
            CrowLog.info("[crowd] update: not updated: \(error.localizedDescription)")
            try? host.folder.advance(&record, to: .failed, reason: error.localizedDescription)
            await host.changed()
        }
    }

    /// Checks out the wanted commit in Crow's own clone, builds it, and returns
    /// the folder with the result.
    private func compile(_ commit: String?) async throws -> String {
        let source = host.folder.source
        let files = FileManager.default
        if !files.fileExists(atPath: source.appendingPathComponent(".git").path) {
            let partial = source.appendingPathExtension("partial")
            try? files.removeItem(at: partial)
            try? files.removeItem(at: source)
            try await run(
                ["git", "clone", "--quiet", "--no-tags", "--filter=blob:none", "--single-branch", "--branch", "main",
                 Self.repository, partial.path], in: nil, orSay: "Crow's source couldn't be downloaded.")
            try files.moveItem(at: partial, to: source)
        }
        try await run(
            ["git", "fetch", "--quiet", "--no-tags", "origin", "+refs/heads/main:refs/remotes/origin/main"], in: source,
            orSay: "The newest version couldn't be downloaded.")
        let target = try await run(
            ["git", "rev-parse", "--verify", "--quiet", "\(commit ?? "origin/main")^{commit}"], in: source,
            orSay: "\(commit ?? "main") isn't a commit of Crow's main branch.")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try await run(
            ["git", "merge-base", "--is-ancestor", target, "origin/main"], in: source,
            orSay: "\(commit ?? "main") isn't a commit of Crow's main branch.")
        let now = host.build.compareSha
        guard !target.hasPrefix(now) else { throw UpdateError("Crow is already at \(host.build.gitSha).") }
        // A build of a commit that main doesn't have answers no.
        if await host.run(["git", "merge-base", "--is-ancestor", target, now], source).code == 0 {
            throw UpdateError("\(target.prefix(7)) is older than this Crow (\(host.build.gitSha)). To go back, roll back.")
        }
        try await run(["git", "checkout", "--quiet", "--force", "--detach", target], in: source, orSay: "\(target.prefix(7)) couldn't be checked out.")
        // SwiftPM's build plan from last time. With it, a file that the new
        // version adds or removes under `Packages/` fails the build.
        try? files.removeItem(at: source.appendingPathComponent(".build/\(host.configuration).yaml"))
        try await run(
            ["nice", "-n", "10", "make", "daemon", "CONFIG=\(host.configuration)"], in: source,
            orSay: "Crow \(target.prefix(7)) couldn't be built.")
        let output = source.appendingPathComponent(".build/\(host.configuration)").resolvingSymlinksInPath().path
        let built = try UpdateFolder.inspect(output)
        guard let full = built.shaFull, full == target else {
            throw UpdateError("The build says it is \(built.sha), not \(target.prefix(7)).")
        }
        return output
    }

    @discardableResult
    private func run(_ command: [String], in directory: URL?, orSay problem: String) async throws -> String {
        let result = await host.run(command, directory)
        guard result.code == 0 else { throw UpdateError("\(problem) The output is in \(host.folder.buildLog.path).") }
        return result.output
    }

    /// `make daemon` only warns when it can't bundle the agent runtime (no npm),
    /// and then every SDK session would stop working.
    private func checkRuntimeBundle(_ staged: StagedBuild, from running: StagedBuild) throws {
        func has(_ build: StagedBuild) -> Bool {
            ["CrowDaemon_CrowDaemon.bundle", "CrowDaemon_CrowDaemon.bundle/Contents/Resources", "CrowDaemon_CrowDaemon.resources"]
                .contains { FileManager.default.fileExists(
                    atPath: "\(build.directory)/\($0)/\(AgentRuntimeBundle.subdirectory)/\(AgentRuntimeBundle.scriptName)") }
        }
        guard has(staged) || !has(running) else {
            throw UpdateError("The new build has no agent runtime, which this one has, so SDK sessions would stop working. Is npm installed?")
        }
    }

    // MARK: - Status

    func status() -> [String: JSONValue] {
        func text(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
        func build(_ build: StagedBuild?) -> JSONValue {
            guard let build else { return .null }
            return .object(["version": .string(build.version), "sha": .string(build.sha), "build_date": .string(build.buildDate)])
        }
        let busy = work != nil || handingOver
        let noUpdate = busy ? "An update is already under way." : cannotUpdate()
        let noRollback = busy ? "An update is already under way." : cannotRollBack()
        let record = host.folder.record()
        var last: JSONValue = .null
        if let record {
            last = .object([
                "id": .string(record.id), "kind": .string(record.kind.rawValue), "automatic": .bool(record.automatic),
                "phase": .string(record.phase.rawValue), "from": build(record.from), "to": build(record.to),
                "reason": text(record.reason), "notes": .array(record.notes.map(JSONValue.string)),
                "started_at": .string(machineISOString(record.startedAt)),
                "updated_at": .string(machineISOString(record.updatedAt)),
            ])
        }
        return [
            "running": .object([
                "version": .string(host.build.version), "sha": .string(host.build.gitSha),
                "build_date": .string(host.build.buildDate),
            ]),
            "can_update": .bool(noUpdate == nil), "cannot_update_reason": text(noUpdate),
            "can_roll_back": .bool(noRollback == nil), "cannot_roll_back_reason": text(noRollback),
            "previous": build(host.folder.active()?.previous?.build),
            "last": last,
            "log": .string(host.folder.buildLog.path),
            "log_line": work == nil ? .null : text(logLine()),
        ]
    }

    /// The last line of the build log.
    private func logLine() -> String? {
        guard let file = try? FileHandle(forReadingFrom: host.folder.buildLog) else { return nil }
        defer { try? file.close() }
        let end = (try? file.seekToEnd()) ?? 0
        try? file.seek(toOffset: end > 2048 ? end - 2048 : 0)
        let tail = String(decoding: (try? file.readToEnd()) ?? Data(), as: UTF8.self)
        return tail.split(whereSeparator: \.isNewline).last.map { String($0.prefix(200)) }
    }
}

extension UpdateService.Host {
    static func live(
        options: DaemonOptions, arguments: [String], build: BuildInfo, launched: BaseBinary?,
        changed: @escaping @Sendable () async -> Void
    ) -> UpdateService.Host {
        let folder = UpdateFolder.live
        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        return UpdateService.Host(
            folder: folder, program: ActiveBuildLauncher.ownPath(), launched: launched, build: build,
            state: StateLocation(
                appSupport: JSONStore.defaultDirectory.path, config: ConfigStore.configURL(devRoot: options.devRoot).path),
            webDir: options.webDir, configuration: configuration,
            run: { await runTool($0, in: $1, log: folder.buildLog) },
            freeBytes: { url in
                let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
                return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
            },
            handOver: { CrowDaemon.requestUpdate($0, arguments: arguments) },
            changed: changed)
    }

    /// On a thread of its own, since a build takes minutes.
    static func runTool(_ command: [String], in directory: URL?, log: URL) async -> (code: Int32, output: String) {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: runTool(command, in: directory, appendingTo: log))
            }
        }
    }

    private static func runTool(_ command: [String], in directory: URL?, appendingTo log: URL) -> (code: Int32, output: String) {
        let files = FileManager.default
        if !files.fileExists(atPath: log.path) { files.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        guard let output = try? FileHandle(forWritingTo: log) else { return (-1, "") }
        defer { try? output.close() }
        let start = (try? output.seekToEnd()) ?? 0
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command
        process.currentDirectoryURL = directory
        process.environment = buildEnvironment(ShellEnvironment.shared.env)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        do { try process.run() } catch {
            try? output.write(contentsOf: Data("\(error.localizedDescription)\n".utf8))
            return (-1, "")
        }
        process.waitUntilExit()
        guard let input = try? FileHandle(forReadingFrom: log) else { return (process.terminationStatus, "") }
        defer { try? input.close() }
        try? input.seek(toOffset: start)
        // Only git's answers are read, and they are short.
        return (process.terminationStatus, String(decoding: (try? input.read(upToCount: 4096)) ?? Data(), as: UTF8.self))
    }

    /// A build needs no key, and none of Crow's own settings: `CROW_VERSION`
    /// would change what it says it is.
    static func buildEnvironment(_ environment: [String: String]) -> [String: String] {
        var kept = environment.filter { name, _ in
            !["CROW_", "ANTHROPIC_", "OPENAI_", "CLAUDE", "GIT_"].contains { name.hasPrefix($0) }
        }
        kept["GIT_TERMINAL_PROMPT"] = "0"
        return kept
    }
}
