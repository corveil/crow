import CrowCore
import CrowIPC
import Foundation

/// Runs an update or a rollback from outside the `crowd` it replaces (ADR 0056).
///
/// `crowd` shuts down and turns into this, in the same process, so whatever
/// started it (the desktop app, launchd, systemd) still has its pid. It is the
/// build being left, which is known to work. It copies the state, starts the
/// other build on trial, and either commits or puts everything back. Then it
/// stays as the parent of the `crowd` that runs, passes signals on, and ends
/// the way that one ends.
///
/// Every step is saved before it is taken, so a power cut at any point leaves
/// a record that ``UpdateRecovery`` finishes at the next start.
public final class UpdateSupervisor {
    public struct Timing: Sendable {
        /// How long a build on trial may take to say it is ready: migrations,
        /// and the first launch of a new binary, which macOS checks.
        public var ready: TimeInterval = 180
        /// How often, and how many times in a row, it then has to answer.
        public var probeInterval: TimeInterval = 1
        public var probesToPass = 5
        public var probeDeadline: TimeInterval = 45
        /// How long the whole start may take once the trial has passed.
        public var start: TimeInterval = 180
        /// How long a crash or a hang after the trial still rolls back.
        public var watch: TimeInterval = 600
        public var watchInterval: TimeInterval = 5
        /// Probes in a row without an answer that count as a hang.
        public var watchMisses = 18
        public var stopGrace: TimeInterval = 15
        public var stateCheck: TimeInterval = 60
        public var retryRestore: TimeInterval = 10
        /// Starts of the old build after a rollback before giving up.
        public var starts = 3
        public var quickExit: TimeInterval = 60

        public init() {}
    }

    /// What the process does once ``run()`` is done.
    public enum Ending: Equatable {
        case exit(Int32)
        case raise(Int32)
        /// The running `crowd` began the next update: become its supervisor.
        case handOver(StagedBuild)
    }

    /// The exit code of a supervised `crowd` that asks for the next update.
    public static let handOverCode: Int32 = 75
    public static let trialVariable = "CROW_UPDATE_TRIAL"
    public static let supervisedVariable = "CROW_UPDATE_SUPERVISED"
    public static let checkStateFlag = "--check-state"
    public static let superviseFlag = "--supervise-update"

    private let folder: UpdateFolder
    private let arguments: [String]
    private let environment: [String: String]
    private let timing: Timing
    private let probe: () -> Bool
    private let stopRequested: () -> Bool
    private let log: (String) -> Void

    /// - Parameters:
    ///   - arguments: what the `crowd` being replaced was started with.
    ///   - probe: whether the `crowd` that runs answers.
    public init(
        folder: UpdateFolder, arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timing: Timing = Timing(), probe: @escaping () -> Bool,
        stopRequested: @escaping () -> Bool = { SupervisorSignals.stopRequested != 0 },
        log: @escaping (String) -> Void = { CrowLog.info("[crowd] update: \($0)") }
    ) {
        self.folder = folder
        self.arguments = arguments
        self.environment = environment
        self.timing = timing
        self.probe = probe
        self.stopRequested = stopRequested
        self.log = log
    }

    /// - Parameter fallback: the build to keep running when there is nothing
    ///   to do, so a lost record never leaves the machine without Crow.
    public func run(fallback: StagedBuild) -> Ending {
        guard let lock = SupervisorLock.acquire(in: folder) else {
            log("another Crow is already being updated here")
            return .exit(1)
        }
        return withExtendedLifetime(lock) { supervise(fallback: fallback) }
    }

    private func supervise(fallback: StagedBuild) -> Ending {
        while true {
            guard var record = folder.record(), record.phase == .stopping, let target = record.to else {
                log("no update to run; starting \(fallback.sha) again")
                return serve(fallback)
            }
            let snapshot = StateSnapshot(folder: folder.snapshot(record.id), state: record.state)
            do {
                try folder.advance(&record, to: .snapshotting)
                try snapshot.take()
            } catch {
                return giveUp(&record, "Crow's state couldn't be copied first: \(error.localizedDescription)")
            }
            if record.kind == .rollback {
                do {
                    try prepareOlderState(&record, for: target)
                } catch {
                    // Nothing in place was changed: see `prepareOlderState`.
                    return giveUp(&record, error.localizedDescription)
                }
            }

            log("starting \(target.sha) on trial")
            switch runTrial(&record, of: target) {
            case .stopped:
                // The record stays at `trial`, so the next start puts the
                // state back.
                return .exit(0)
            case .failed(let reason):
                return rollBack(&record, snapshot: snapshot, reason: reason)
            case .passed(let child):
                switch keepWatch(over: child, &record) {
                case .ended(let ending): return ending
                case .rollBackNow: continue
                }
            }
        }
    }

    // MARK: - Trial

    private enum TrialResult {
        case passed(ChildProcess)
        case failed(String)
        case stopped
    }

    private func runTrial(_ record: inout UpdateRecord, of build: StagedBuild) -> TrialResult {
        try? FileManager.default.removeItem(at: folder.trial)
        let child: ChildProcess
        do {
            try folder.advance(&record, to: .trial)
            child = try start(build, trial: record.id)
        } catch { return .failed(error.localizedDescription) }

        // 1. It says it is ready: state opened, migrated and served.
        var deadline = Date().addingTimeInterval(timing.ready)
        while true {
            if stopRequested() { return stop(child) }
            if let report = folder.trialReport(), report.id == record.id {
                if let problem = report.problem { return fail(child, problem) }
                guard report.sha == build.sha else {
                    return fail(child, "The build says it is \(report.sha), not \(build.sha).")
                }
                break
            }
            if let end = child.poll() { return .failed("It \(end.text) before it was ready.") }
            guard Date() < deadline else { return fail(child, "It wasn't ready after \(Int(timing.ready)) seconds.") }
            usleep(100_000)
        }

        // 2. It stays up and answers.
        deadline = Date().addingTimeInterval(timing.probeDeadline)
        var answers = 0
        while answers < timing.probesToPass {
            if stopRequested() { return stop(child) }
            if let end = child.poll() { return .failed("It started, then \(end.text).") }
            guard Date() < deadline else { return fail(child, "It started, but stopped answering.") }
            answers = probe() ? answers + 1 : 0
            pause(timing.probeInterval)
        }

        // 3. Commit. The pointer is what makes it the build that runs, so it
        // goes first: recovery reads a record still at `trial` against it.
        let before = folder.active()
        do {
            let previous = ActiveBuild.Previous(build: record.from, snapshotID: record.id)
            try folder.save(ActiveBuild(
                base: record.base, build: build, previous: record.kind == .update ? previous : nil,
                state: record.state))
            try folder.advance(&record, to: record.kind == .update ? .watching : .done)
        } catch {
            if let before { try? folder.save(before) } else { try? FileManager.default.removeItem(at: folder.activeURL) }
            return fail(child, "The result couldn't be saved: \(error.localizedDescription)")
        }
        log("\(build.sha) passed its trial")
        return .passed(child)
    }

    private func fail(_ child: ChildProcess, _ reason: String) -> TrialResult {
        child.stop(grace: timing.stopGrace)
        SupervisorSignals.child = 0
        return .failed(reason)
    }

    private func stop(_ child: ChildProcess) -> TrialResult {
        child.stop(grace: timing.stopGrace)
        return .stopped
    }

    // MARK: - After the trial

    private enum WatchResult {
        case ended(Ending)
        case rollBackNow
    }

    /// Waits for the committed build. In the first minutes of an update, a
    /// crash or a hang becomes a rollback, as if a person had asked for it: the
    /// build has worked since, so what it did has to be kept.
    private func keepWatch(over child: ChildProcess, _ record: inout UpdateRecord) -> WatchResult {
        // A build gone back to has nothing behind it, so it is started again
        // when it ends at once, not taken back.
        guard record.kind == .update else { return .ended(serve(record.to ?? record.from, running: child)) }
        let began = Date(), until = began.addingTimeInterval(timing.watch)
        var misses = 0, answered = false
        while Date() < until {
            pause(timing.watchInterval)
            var problem: String?
            if let end = child.poll() {
                if stopRequested() || end == .exited(0) || end == .exited(Self.handOverCode) {
                    return .ended(ending(end, of: record.to ?? record.from))
                }
                problem = "After its trial, it \(end.text)."
            } else {
                if probe() {
                    (misses, answered) = (0, true)
                } else {
                    misses += 1
                }
                let hangs = answered ? misses >= timing.watchMisses : Date().timeIntervalSince(began) > timing.start
                if hangs, !stopRequested() {
                    child.stop(grace: timing.stopGrace)
                    problem = answered
                        ? "After its trial, it stopped answering."
                        : "After its trial, it didn't finish starting."
                }
            }
            guard let problem else { continue }
            SupervisorSignals.child = 0
            log("\(record.to?.sha ?? "?") failed; going back to \(record.from.sha). \(problem)")
            let back = UpdateRecord(
                kind: .rollback, automatic: true, phase: .stopping, from: record.to ?? record.from, to: record.from,
                base: record.base, state: record.state, undoes: record.id, reason: problem)
            do { try folder.save(back) } catch {
                log("the rollback couldn't be saved: \(error.localizedDescription)")
                return .ended(.exit(1))
            }
            return .rollBackNow
        }
        // Unless `crowd` began another one meanwhile.
        if var current = folder.record(), current.id == record.id, current.phase == .watching {
            try? folder.advance(&current, to: .done)
        }
        return .ended(ending(child.waitUntilEnd(), of: record.to ?? record.from))
    }

    private func ending(_ end: ChildEnd, of build: StagedBuild) -> Ending {
        SupervisorSignals.child = 0
        switch end {
        case .exited(Self.handOverCode): return .handOver(build)
        case .exited(let code): return .exit(code)
        case .signalled(let signal): return .raise(signal)
        }
    }

    // MARK: - Going back

    private func rollBack(_ record: inout UpdateRecord, snapshot: StateSnapshot, reason: String) -> Ending {
        SupervisorSignals.child = 0
        log("\(record.to?.sha ?? "?") failed its trial; going back to \(record.from.sha). \(reason)")
        while true {
            do {
                try folder.advance(&record, to: .restoring, reason: reason)
                try snapshot.restore()
                try folder.advance(&record, to: .rolledBack)
                break
            } catch {
                // Most likely a full disk. The old build must not start on
                // half-restored state, and giving up would leave nobody to
                // finish.
                log("the state couldn't be put back, trying again: \(error.localizedDescription)")
                if stopRequested() { return .exit(0) }
                pause(timing.retryRestore)
            }
        }
        return serve(record.from)
    }

    private func giveUp(_ record: inout UpdateRecord, _ reason: String) -> Ending {
        log("not updated: \(reason)")
        try? folder.advance(&record, to: .failed, reason: reason)
        return serve(record.from)
    }

    /// Runs `build` without a trial, and again when it ends at once: nobody may
    /// be there to start it. `child` is its first start, when it runs already.
    private func serve(_ build: StagedBuild, running child: ChildProcess? = nil) -> Ending {
        var attempt = 1, child = child
        while true {
            if child == nil, stopRequested() { return .exit(0) }
            let began = Date()
            let end: ChildEnd
            do {
                end = try (child ?? start(build, trial: nil)).waitUntilEnd()
            } catch {
                log(error.localizedDescription)
                end = .exited(1)
            }
            SupervisorSignals.child = 0
            child = nil
            let wanted = end == .exited(0) || end == .exited(Self.handOverCode) || stopRequested()
            if wanted || attempt >= timing.starts || Date().timeIntervalSince(began) > timing.quickExit {
                return ending(end, of: build)
            }
            attempt += 1
            log("\(build.sha) \(end.text); starting it again")
            pause(min(timing.retryRestore, Double(attempt)))
        }
    }

    private func start(_ build: StagedBuild, trial: String?) throws -> ChildProcess {
        var environment = environment
        environment[Self.supervisedVariable] = String(getpid())
        environment[Self.trialVariable] = trial
        let child = try ChildProcess.spawn(build.crowdPath, arguments, environment: environment)
        SupervisorSignals.child = child.pid
        // A stop that came in between reached nobody.
        if stopRequested() { kill(child.pid, SIGTERM) }
        return child
    }

    /// Sleeps, and returns early when a signal comes in.
    private func pause(_ seconds: TimeInterval) {
        usleep(UInt32(max(0, seconds) * 1_000_000))
    }

    // MARK: - State for an older build

    /// Makes `store.json`, `config.json` and the SDK event store readable for
    /// `build`, which checks each itself. The result goes in place only once
    /// it can read all three, so a throw leaves the state as it was.
    private func prepareOlderState(_ record: inout UpdateRecord, for build: StagedBuild) throws {
        let work = folder.snapshot(record.id).appendingPathComponent("prepared", isDirectory: true)
        let files = FileManager.default
        try? files.removeItem(at: work)
        try files.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let current = StateSnapshot(folder: folder.snapshot(record.id), state: record.state).before
        let update = record.undoes.map { folder.snapshot($0) }

        var options = StateFile.allCases.reduce(into: [StateFile: [StateFile.Option]]()) { all, file in
            all[file] = file.options(
                current: current, original: update?.appendingPathComponent("before", isDirectory: true),
                migrated: update?.appendingPathComponent("migrated", isDirectory: true))
        }
        for (file, choices) in options where !choices.isEmpty { try choices[0].write(file, to: work) }
        while true {
            let problems = try check(work, with: build)
            if problems.isEmpty { break }
            for (name, problem) in problems.sorted(by: { $0.key < $1.key }) {
                guard let file = StateFile(rawValue: name), (options[file]?.count ?? 0) > 1 else {
                    throw UpdateError("Crow \(build.sha) can't read \(name), and no older copy it can read exists: \(problem)")
                }
                options[file]?.removeFirst()
                try options[file]?[0].write(file, to: work)
            }
        }
        record.notes = StateFile.allCases.compactMap { options[$0]?.first?.note }
        try folder.advance(&record, to: .preparing)
        try StateFile.install(from: work, snapshot: StateSnapshot(folder: folder.snapshot(record.id), state: record.state))
    }

    /// Asks `build` which of the files in `directory` it can't read.
    private func check(_ directory: URL, with build: StagedBuild) throws -> [String: String] {
        let answer = directory.appendingPathComponent(StateCheckReport.fileName)
        try? FileManager.default.removeItem(at: answer)
        let child = try ChildProcess.spawn(
            build.crowdPath, [Self.checkStateFlag, directory.path], environment: environment)
        let deadline = Date().addingTimeInterval(timing.stateCheck)
        while true {
            if let end = child.poll() {
                guard end == .exited(0), let data = try? Data(contentsOf: answer),
                      let report = try? JSONDecoder().decode(StateCheckReport.self, from: data) else {
                    throw UpdateError("Crow \(build.sha) couldn't check the state: it \(end.text).")
                }
                return report.problems
            }
            guard Date() < deadline else {
                child.stop(grace: 1)
                throw UpdateError("Crow \(build.sha) didn't finish checking the state.")
            }
            usleep(50_000)
        }
    }
}

/// What `crowd --check-state <folder>` writes into that folder.
public struct StateCheckReport: Codable, Sendable, Equatable {
    public static let fileName = "check.json"
    /// File name to why it can't be read.
    public var problems: [String: String]
    public init(problems: [String: String]) { self.problems = problems }
}

/// The state files a build refuses, or empties, when a newer one wrote them.
public enum StateFile: String, CaseIterable, Sendable {
    case store = "store.json"
    case config = "config.json"
    case events = "agent-runtime.sqlite"

    struct Option {
        var data: () throws -> [(suffix: String, source: Source)]
        /// What the operator should know when this one is used.
        var note: String?
        enum Source { case bytes(Data), file(URL) }

        func write(_ file: StateFile, to directory: URL) throws {
            let files = FileManager.default
            for suffix in ["", "-wal", "-shm"] {
                try? files.removeItem(at: directory.appendingPathComponent(file.rawValue + suffix))
            }
            for (suffix, source) in try data() {
                let target = directory.appendingPathComponent(file.rawValue + suffix)
                switch source {
                case .bytes(let bytes):
                    guard files.createFile(atPath: target.path, contents: bytes, attributes: [.posixPermissions: 0o600])
                    else { throw UpdateError("Couldn't write \(target.path).") }
                case .file(let url): try files.copyItem(at: url, to: target)
                }
            }
        }
    }

    /// What to try, the one that keeps most first.
    func options(current: URL, original: URL?, migrated: URL?) -> [Option] {
        let files = FileManager.default
        func copy(_ directory: URL?, note: String?) -> Option? {
            guard let url = directory?.appendingPathComponent(rawValue), files.fileExists(atPath: url.path) else { return nil }
            return Option(data: {
                [("", .file(url))] + (files.fileExists(atPath: url.path + "-wal")
                    ? [("-wal", .file(URL(fileURLWithPath: url.path + "-wal")))] : [])
            }, note: note)
        }
        func json(_ directory: URL?) -> JSONValue? {
            (directory?.appendingPathComponent(rawValue)).flatMap { try? Data(contentsOf: $0) }
                .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        }
        func write(_ value: JSONValue, note: String?) -> Option {
            Option(data: {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                return [("", .bytes(try encoder.encode(value)))]
            }, note: note)
        }

        let asItIs = copy(current, note: nil)
        if self == .events {
            return [asItIs, copy(original, note: "SDK sessions' conversations show only up to the update. The sessions themselves continue.")]
                .compactMap { $0 }
        }
        let now = json(current), then = json(original), after = json(migrated)
        var options: [Option] = []
        if let now, let then, let after,
           // Live activity: an old value would be wrong, not just old.
           let merged = StateMerge.undo(
               current: now, migrated: after, original: then, skipping: self == .store ? ["hookStates"] : []) {
            options.append(merged == now ? asItIs! : write(merged, note: nil))
        } else if let asItIs {
            options.append(asItIs)
        }
        if let now, let then {
            options.append(write(
                StateMerge.carry(current: now, into: then),
                note: self == .store
                    ? "Sessions are as they were at the update, plus the ones started since."
                    : "Settings are as they were at the update, plus the workspaces and jobs added since."))
        }
        if let old = copy(original, note: self == .store
            ? "Sessions are as they were at the update. The ones started since are missing from the list."
            : "Settings are as they were at the update.") { options.append(old) }
        return options
    }

    /// Puts the files in `directory` in place.
    static func install(from directory: URL, snapshot: StateSnapshot) throws {
        let files = FileManager.default
        for file in allCases {
            let source = directory.appendingPathComponent(file.rawValue)
            guard files.fileExists(atPath: source.path) else { continue }
            let target = file == .config ? snapshot.state.config : snapshot.state.appSupport + "/" + file.rawValue
            if files.contentsEqual(atPath: source.path, andPath: target),
               !files.fileExists(atPath: source.path + "-wal") { continue }
            for suffix in ["-wal", "-shm"] { try? files.removeItem(atPath: target + suffix) }
            try snapshot.place(source.path, at: target)
            if files.fileExists(atPath: source.path + "-wal") {
                try snapshot.place(source.path + "-wal", at: target + "-wal")
            }
        }
    }
}
