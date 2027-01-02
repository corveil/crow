#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import CrowCore
import CrowPersistence
import CrowUpdate
import Foundation
import Hummingbird

/// The parts of an update that are this process (ADR 0058): what `crowd` was
/// started as, its start on trial, and handing over to the supervisor.
extension CrowDaemon {
    /// The entry point. `crowd` starts in one of four ways:
    /// - to check state for a rollback (`--check-state <folder>`);
    /// - as the supervisor of an update (`--supervise-update …`);
    /// - as the binary an update replaced, which becomes the active build;
    /// - as the daemon.
    public static func main(arguments: [String] = CommandLine.arguments) async throws {
        let rest = Array(arguments.dropFirst())
        if rest.first == UpdateSupervisor.checkStateFlag, rest.count == 2 {
            exit(await checkState(in: URL(fileURLWithPath: rest[1], isDirectory: true)))
        }
        if rest.first == UpdateSupervisor.superviseFlag { supervise(Array(rest.dropFirst())) }
        if ActiveBuildLauncher.rollbackWaits(for: ActiveBuildLauncher.ownPath()) {
            log("update: going back to the build before, as asked")
            supervise(rest)
        }
        ActiveBuildLauncher.run(arguments)
        try await run(arguments: arguments)
    }

    /// Writes ``StateCheckReport`` for the files in `directory`, and touches
    /// nothing else.
    static func checkState(in directory: URL) async -> Int32 {
        let problems = await StateReadability.problems(
            store: directory.appendingPathComponent("store.json"),
            config: directory.appendingPathComponent("config.json"), events: directory)
        do {
            try JSONEncoder().encode(StateCheckReport(problems: problems))
                .write(to: directory.appendingPathComponent(StateCheckReport.fileName), options: .atomic)
            return 0
        } catch {
            return 1
        }
    }

    private static func supervise(_ arguments: [String]) -> Never {
        SupervisorSignals.install()
        let folder = UpdateFolder.live
        let options = DaemonOptions.parse(["crowd"] + arguments)
        let ending: UpdateSupervisor.Ending
        do {
            let fallback = try folder.record()?.from ?? UpdateFolder.inspect(
                ((ActiveBuildLauncher.ownPath() ?? "") as NSString).deletingLastPathComponent)
            ending = UpdateSupervisor(
                folder: folder, arguments: arguments,
                probe: { HealthProbe.answers(host: options.host, port: options.httpPort) }
            ).run(fallback: fallback)
        } catch {
            log("update: \(error.localizedDescription)")
            ending = .exit(1)
        }
        CrowLog.flush(timeout: 1.0)
        switch ending {
        case .exit(let code): exit(code)
        case .raise(let signalNumber):
            // So a login item that restarts crowd after a crash still does.
            signal(signalNumber, SIG_DFL)
            raise(signalNumber)
            exit(128 + signalNumber)
        case .handOver(let build):
            ActiveBuildLauncher.replaceProcess(
                with: build.crowdPath, arguments: [UpdateSupervisor.superviseFlag] + arguments)
            log("update: couldn't become the supervisor of the next update: \(String(cString: strerror(errno)))")
            CrowLog.flush(timeout: 1.0)
            exit(1)
        }
    }

    /// What the supervisor told this `crowd` when it started it.
    struct UpdateLaunch {
        /// The update this build is on trial for.
        var trialID: String?
        /// The supervisor, this process's parent.
        var supervisor: pid_t?

        /// Reads it from the environment and removes it there, before an agent
        /// or a tool can inherit it.
        static func take() -> UpdateLaunch {
            let environment = ProcessInfo.processInfo.environment
            let parent = environment[UpdateSupervisor.supervisedVariable].flatMap(pid_t.init)
            let trial = environment[UpdateSupervisor.trialVariable]
            unsetenv(UpdateSupervisor.supervisedVariable)
            unsetenv(UpdateSupervisor.trialVariable)
            return UpdateLaunch(trialID: trial, supervisor: parent)
        }

        var isSupervised: Bool { supervisor.map { $0 == getppid() } ?? false }
    }

    /// Set once, early in ``run(arguments:)``.
    nonisolated(unsafe) static var updateLaunch = UpdateLaunch()

    /// Stops when the supervisor is gone. Whatever started Crow watches the
    /// supervisor's pid, so it takes Crow to be down and may start another.
    static func stopWithSupervisor() {
        guard updateLaunch.isSupervised else { return }
        Task.detached {
            while updateLaunch.isSupervised { try? await Task.sleep(for: .seconds(2)) }
            log("update: the supervisor is gone, stopping")
            kill(getpid(), SIGTERM)
        }
    }

    // MARK: - On trial

    /// Before a build on trial opens any state: a file it can't read would be
    /// treated as empty.
    static func checkStateOnTrial(_ options: DaemonOptions, storeDirectory: URL, build: BuildInfo) async {
        guard let id = updateLaunch.trialID else { return }
        // The supervisor puts the state back, so without one don't touch it.
        guard updateLaunch.isSupervised else { exit(1) }
        let problems = await StateReadability.problems(
            store: storeDirectory.appendingPathComponent("store.json"),
            config: ConfigStore.configURL(devRoot: options.devRoot), events: storeDirectory)
        guard problems.isEmpty else {
            endTrial(id, build, problems.sorted { $0.key < $1.key }.map { "It can't read \($0.key): \($0.value)." }.joined(separator: " "))
        }
    }

    /// Holds a build on trial here, with its state open and nothing else
    /// started: no poll, no job, no message to an agent. It reports itself,
    /// answers ``HealthProbe`` on Crow's port, and returns once the supervisor
    /// has committed. The supervisor watches the rest of the start, and goes
    /// back from that too.
    static func holdOnTrial(_ options: DaemonOptions, store: JSONStore, build: BuildInfo) async {
        guard let id = updateLaunch.trialID else { return }
        let folder = UpdateFolder.live
        if let missing = StaticAssets.missingFile() { endTrial(id, build, "Its web UI has no \(missing).") }
        do {
            try StateReadability.write(
                store: store.data, config: ConfigStore.loadConfig(devRoot: options.devRoot),
                to: folder.snapshot(id).appendingPathComponent("migrated", isDirectory: true))
        } catch { endTrial(id, build, "It couldn't write its state: \(error.localizedDescription)") }

        let router = Router(context: CrowHTTPContext.self)
        router.get("/health") { _, _ in "ok" }
        router.get(RouterPath(HealthProbe.path)) { _, _ in "ok" }
        let busy: @Sendable (Request, CrowHTTPContext) async throws -> Response = { _, _ in
            Response(
                status: .serviceUnavailable, headers: [.contentType: "text/plain; charset=utf-8", .retryAfter: "5"],
                body: .init(byteBuffer: .init(string: "Crow is being updated. It is back in a moment.\n")))
        }
        router.get("**", use: busy)
        router.post("**", use: busy)
        let app = Application(
            router: router,
            configuration: .init(address: .hostname(options.host, port: options.httpPort), serverName: "crowd"),
            onServerRunning: { _ in
                log("update: on trial as \(build.gitSha)")
                do { try folder.save(UpdateFolder.TrialReport(id: id, sha: build.gitSha)) } catch {
                    log("update: couldn't report: \(error.localizedDescription)")
                }
            })
        let server = Task {
            do { try await app.runService(gracefulShutdownSignals: []) } catch {
                // Cancelled below, it may end with an error of any kind.
                guard !Task.isCancelled else { return }
                endTrial(id, build, "It couldn't listen on port \(options.httpPort): \(error)")
            }
        }
        while true {
            if let record = folder.record(), record.id == id, [.watching, .done].contains(record.phase) { break }
            guard updateLaunch.isSupervised else { exit(1) }
            try? await Task.sleep(for: .milliseconds(200))
        }
        server.cancel()
        await server.value
        log("update: passed the trial, starting")
    }

    private static func endTrial(_ id: String, _ build: BuildInfo, _ problem: String) -> Never {
        log("update: trial failed: \(problem)")
        try? UpdateFolder.live.save(UpdateFolder.TrialReport(id: id, sha: build.gitSha, problem: problem))
        CrowLog.flush(timeout: 1.0)
        exit(1)
    }

    /// Finishes an update that lost its supervisor. Before any state is opened.
    static func recoverUpdate() {
        guard updateLaunch.trialID == nil else { return }
        do {
            switch try UpdateRecovery.run(folder: .live, supervised: updateLaunch.isSupervised) {
            case .nothing: break
            case .finished(let record): log("update: \(record.id) ended as \(record.phase.rawValue)")
            case .inProgress:
                log("update: Crow is being updated by another process — exiting")
                CrowLog.flush(timeout: 1.0)
                exit(1)
            }
        } catch {
            // Starting on half-restored state would lose more than not starting.
            log("FATAL: an update was cut short and Crow's state can't be put back: \(error.localizedDescription). "
                + "The copy from before it is in \(UpdateFolder.live.snapshots.path).")
            CrowLog.flush(timeout: 1.0)
            exit(1)
        }
    }

    // MARK: - Handing over

    /// The update `run()` hands over to once it has shut down.
    nonisolated(unsafe) static var pendingUpdate: UpdateRecord?

    /// Shuts down the way ``requestReexec()`` does, then hands over. A shutdown
    /// that hangs must not keep the operator from leaving this build.
    static func requestUpdate(_ record: UpdateRecord, arguments: [String]) {
        pendingUpdate = record
        Task.detached {
            try? await Task.sleep(for: .milliseconds(400))
            // Not `raise`: that signals this thread, which may block it.
            kill(getpid(), SIGTERM)
        }
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 20)
            log("update: the shutdown takes too long, going on")
            handOver(record, arguments)
        }
    }

    static func handOver(_ record: UpdateRecord, _ arguments: [String]) -> Never {
        releaseLocks()
        log("update: \(record.kind.rawValue) from \(record.from.sha) to \(record.to?.sha ?? "?")")
        CrowLog.flush(timeout: 1.0)
        if updateLaunch.isSupervised { _exit(UpdateSupervisor.handOverCode) }
        let rest = Array(arguments.dropFirst())
        ActiveBuildLauncher.replaceProcess(
            with: record.from.crowdPath, arguments: [UpdateSupervisor.superviseFlag] + rest)
        var failed = record
        try? UpdateFolder.live.advance(
            &failed, to: .failed, reason: "The updater couldn't start: \(String(cString: strerror(errno)))")
        reexec(arguments)
        exit(1)
    }
}
