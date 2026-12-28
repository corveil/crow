import CrowCore
import Foundation

/// Keeps the clock of the checks that wait for a date (crow#2021, ADR 0046).
/// When some are due, it starts one session for all of them, and it closes a
/// release whose checks all have a result.
///
/// The times are in the release records, and nothing here is remembered that a
/// restart would lose: a time that passed while Crow or the Mac was off is
/// simply past at the next look. A session is written down before it opens, so
/// a restart in between can't start a second one.
///
/// It runs only while the trial `release.approvals` is on, and starts nothing
/// that no approval covers. The sessions run the checks; it runs none.
public actor ReleaseSchedule {
    /// A session to start.
    public struct Start: Equatable, Sendable {
        /// The id it must get.
        public var session: UUID
        public var workspace: UUID
        /// The session of the release, when all of it is about one release.
        public var parent: UUID?
        public var name: String
        public var prompt: String
        /// `owner/name@version`, each once.
        public var releases: [String]
    }

    /// How a session is doing.
    public enum SessionState: Equatable, Sendable {
        /// It is starting, or Crow just did and doesn't know yet.
        case unknown
        /// It never opened, or was archived, completed or deleted.
        case gone
        /// Its turn ended.
        case idle
        case busy
        /// It waits for an AWS sign-in (crow#2014).
        case aws
    }

    public struct IO: Sendable {
        /// The workspace whose Manager tests a release; throws why there is none.
        public var workspace: @Sendable (ReleaseRecord) async throws -> UUID
        /// Returns once the session took its prompt. Throws why it didn't, and
        /// leaves no session then.
        public var start: @Sendable (Start) async throws -> Void
        public var state: @Sendable (UUID) async -> SessionState

        public init(
            workspace: @escaping @Sendable (ReleaseRecord) async throws -> UUID,
            start: @escaping @Sendable (Start) async throws -> Void,
            state: @escaping @Sendable (UUID) async -> SessionState
        ) {
            self.workspace = workspace
            self.start = start
            self.state = state
        }
    }

    /// A session that did nothing for this long without a result is over.
    static let idleFor: TimeInterval = 3600
    /// How long after such a session, and after one that couldn't start, the
    /// next one may start.
    static let retryAfter: TimeInterval = 3600
    static let restartAfter: TimeInterval = 10 * 60
    /// How much of a first prompt the list of checks may take: half of what
    /// ``ManagerCreation/maxPromptBytes`` allows.
    static let maxListBytes = ManagerCreation.maxPromptBytes / 2
    /// How long a release stays open after its last result: the session may
    /// still be writing down what it found.
    static let settlesFor: TimeInterval = 10 * 60
    /// How often it looks while something waits, and while nothing does.
    static let every: TimeInterval = 60
    static let everyIdle: TimeInterval = 10 * 60

    private let store: ReleaseStore
    private let io: IO
    private let isOn: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void

    /// Since when each session of a run is idle.
    private var idle: [String: Date] = [:]
    private var lastTick: Date?
    private var ticking = false
    private var again = false
    private var running = false
    private var loop: Task<Void, Never>?

    public init(
        store: ReleaseStore, io: IO, isOn: @escaping @Sendable () -> Bool,
        now: @escaping @Sendable () -> Date = ReleaseRPC.wholeSeconds,
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) }
    ) {
        self.store = store
        self.io = io
        self.isOn = isOn
        self.now = now
        self.log = log
    }

    // MARK: - Running

    /// - Parameter after: seconds until the first look: right after a start Crow
    ///   doesn't know its sessions yet.
    public func start(after: TimeInterval = 30) {
        guard !running else { return }
        running = true
        wait(after)
    }

    public func stop() {
        running = false
        loop?.cancel()
        loop = nil
    }

    private func wait(_ seconds: TimeInterval) {
        loop?.cancel()
        guard running else { return }
        loop = Task { [weak self] in
            // The clock goes on while the Mac sleeps, so this ends when it wakes.
            try? await Task.sleep(for: .seconds(seconds), clock: .continuous)
            guard !Task.isCancelled else { return }
            await self?.fire()
        }
    }

    private func fire() {
        // A task of its own: the timer's may be cancelled, a session that is
        // being started isn't.
        Task {
            await tick()
            wait(waiting ? Self.every : Self.everyIdle)
        }
    }

    /// Whether anything can become due, end or close.
    private var waiting: Bool {
        isOn() && store.transaction { $0.records().records }.contains { record in
            !record.isOver && (!record.openLater.isEmpty || record.isDoneSince(at: now()) != nil)
        }
    }

    /// Looks once at every release. One look at a time: a second call while one
    /// is under way makes that one look again.
    func tick() async {
        guard !ticking else {
            again = true
            return
        }
        ticking = true
        defer { ticking = false }
        repeat {
            again = false
            guard isOn() else { return }
            // A gap: the Mac slept, and nobody could work in that time.
            if let lastTick, now().timeIntervalSince(lastTick) > Self.everyIdle + Self.every { idle = [:] }
            lastTick = now()
            await lookAtRuns()
            await startWhatIsDue()
            closeWhatIsDone()
        } while again
    }

    private func records() -> [ReleaseRecord] { store.transaction { $0.records().records } }

    /// Changes one release's later checks, as the record is now.
    private func change(_ release: String, _ body: (inout ReleaseRecord) -> Void) {
        do {
            try store.transaction { store in
                guard let before = try store.record(ReleaseID(release)) else { return }
                var record = before
                body(&record)
                if record != before { try store.save(record) }
            }
        } catch {
            log("[release] the later checks of \(release) can't be written: \(error.localizedDescription)")
        }
    }

    private func changeRuns(of session: String, in release: String, _ body: (inout ReleaseLaterRun) -> Void) {
        change(release) { record in
            for check in (record.later ?? []).indices {
                for run in (record.later?[check].runs ?? []).indices
                where record.later?[check].runs?[run].session == session && record.later?[check].runs?[run].endedAt == nil {
                    body(&record.later![check].runs![run])
                }
            }
        }
    }

    // MARK: - The sessions that have a check now

    private func lookAtRuns() async {
        var sessions: [String: (releases: [String], opened: Bool)] = [:]
        for record in records() {
            for run in record.openLater.compactMap(\.openRun) {
                var found = sessions[run.session] ?? ([], false)
                if !found.releases.contains(record.id) { found.releases.append(record.id) }
                found.opened = found.opened || run.openedAt != nil
                sessions[run.session] = found
            }
        }
        idle = idle.filter { sessions[$0.key] != nil }
        for (session, (releases, opened)) in sessions.sorted(by: { $0.key < $1.key }) {
            let state = await UUID(uuidString: session).asyncMap(io.state) ?? .gone
            let time = now()
            if state != .idle, state != .unknown { idle[session] = nil }
            switch state {
            case .gone where !opened:
                // Crow stopped between writing it down and opening it.
                releases.forEach { forget(session, in: $0) }
                continue
            case .gone:
                end(session, releases, "it is gone")
                continue
            case .idle, .unknown:
                // One that never gets past starting ends as well.
                let since = idle[session] ?? time
                idle[session] = since
                if time.timeIntervalSince(since) >= Self.idleFor {
                    end(session, releases, "it did nothing for an hour")
                    continue
                }
                if state == .unknown { continue }
            case .busy, .aws: break
            }
            for release in releases {
                changeRuns(of: session, in: release) { run in
                    run.openedAt = run.openedAt ?? time
                    run.waitsForAWS = state == .aws ? true : nil
                }
            }
        }
    }

    private func end(_ session: String, _ releases: [String], _ why: String) {
        idle[session] = nil
        for release in releases {
            let time = now()
            changeRuns(of: session, in: release) { run in
                run.openedAt = run.openedAt ?? time
                run.endedAt = time
            }
            log("[release] \(release): session \(session) ended without a result for a later check: \(why)")
        }
    }

    /// Takes a session that Crow never got to open off the checks.
    private func forget(_ session: String, in release: String) {
        change(release) { record in
            for index in (record.later ?? []).indices where record.later?[index].runs?.contains(where: { $0.session == session }) == true {
                record.later?[index].runs?.removeAll { $0.session == session }
                if record.later?[index].runs?.isEmpty == true { record.later?[index].runs = nil }
            }
        }
    }

    // MARK: - Starting

    /// The checks of `record` that a session may be started for now: none while
    /// one has some of them, or just couldn't start.
    private func ready(_ record: ReleaseRecord) -> [ReleaseLater] {
        let time = now()
        func isRecent(_ run: ReleaseLaterRun, _ wait: TimeInterval) -> Bool { run.endedAt.map { time.timeIntervalSince($0) < wait } ?? false }
        guard record.openLater.allSatisfy({ check in
            check.openRun == nil && check.runs?.contains { $0.couldNotStart && isRecent($0, Self.restartAfter) } != true
        }) else { return [] }
        return record.openLater.filter { check in
            record.state(of: check, at: time).kind == .due
                && check.runs?.contains { !$0.couldNotStart && isRecent($0, Self.retryAfter) } != true
        }
    }

    /// One session for all that is due. A session belongs to one workspace, and
    /// what it may reach comes with that, so releases of two get one each.
    private func startWhatIsDue() async {
        var groups: [UUID: [ReleaseRecord]] = [:]
        for record in records().reversed() where !ready(record).isEmpty {
            do {
                groups[try await io.workspace(record), default: []].append(record)
            } catch {
                // A try like any other, so that it ends as well.
                let session = UUID()
                couldNotStart(session, take([record.id], for: session).records.map(\.id), error)
            }
        }
        for (workspace, records) in groups.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard isOn() else { return }
            let session = UUID()
            let (checks, taken) = take(records.map(\.id), for: session)
            guard let first = taken.first else { continue }
            let start = Start(
                session: session, workspace: workspace,
                parent: taken.count == 1 ? first.session.flatMap(UUID.init(uuidString:)) : nil,
                name: "later checks \(first.repo.split(separator: "/").last ?? "") \(first.version)"
                    + (taken.count > 1 ? " and \(taken.count - 1) more" : ""),
                prompt: ManagerWorkspaceBrief.runSkillCommand(
                    reason: "Crow started this Manager, because these checks of a release are due:\n" + Self.list(checks) + "\n\n",
                    command: "/crow-release later " + taken.map(\.id).joined(separator: " "), thenWait: false),
                releases: taken.map(\.id))
            do {
                try await io.start(start)
                let time = now()
                for release in start.releases { changeRuns(of: session.uuidString, in: release) { $0.openedAt = $0.openedAt ?? time } }
                log("[release] started session \(session.uuidString) for \(checks.count) later checks of \(start.releases.joined(separator: ", "))")
            } catch {
                couldNotStart(session, start.releases, error)
            }
        }
    }

    /// The checks as a list. The session finds its checks on the card, so it
    /// misses none that doesn't fit here.
    static func list(_ checks: [String]) -> String {
        var bytes = 0
        let shown = checks.map { "- \($0)" }.prefix { line in
            bytes += line.utf8.count + 1
            return bytes <= maxListBytes
        }
        let left = checks.count - shown.count
        return (shown + (left > 0 ? ["- and \(left) more, which the card lists"] : [])).joined(separator: "\n")
    }

    /// Writes the session down on every check that is still due, all at once.
    private func take(_ releases: [String], for session: UUID) -> (checks: [String], records: [ReleaseRecord]) {
        var checks: [String] = [], taken: [ReleaseRecord] = []
        for release in releases {
            change(release) { record in
                let due = Set(ready(record).map(\.id)), time = now()
                guard !due.isEmpty else { return }
                for index in (record.later ?? []).indices where due.contains(record.later![index].id) {
                    let check = record.later![index]
                    let late = record.state(of: check, at: time).late.map { " (\(ReleaseLaterState.words($0)) late)" } ?? ""
                    checks.append("\(record.id): \(check.name)\(late): \(check.label)")
                    record.later![index].problem = nil
                    record.later![index].runs = (check.runs ?? []) + [ReleaseLaterRun(session: session.uuidString, startedAt: time)]
                }
                taken.append(record)
            }
        }
        // One that couldn't be saved has no run on disk, so it isn't started.
        let saved = Set(records().filter { $0.openLater.contains { $0.openRun?.session == session.uuidString } }.map(\.id))
        return (checks.filter { line in saved.contains { line.hasPrefix("\($0): ") } }, taken.filter { saved.contains($0.id) })
    }

    /// Ends a session that never opened, with the reason. It counts as a try:
    /// a start that always fails ends with the operator being asked.
    private func couldNotStart(_ session: UUID, _ releases: [String], _ error: Error) {
        for release in releases {
            log("[release] no session could be started for the later checks of \(release): \(error.localizedDescription)")
            let time = now()
            change(release) { record in
                for index in (record.later ?? []).indices where record.later![index].openRun?.session == session.uuidString {
                    record.later![index].endRuns(at: time)
                    record.later![index].problem = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Closing

    private func closeWhatIsDone() {
        let time = now()
        for release in records() where release.isDoneSince(at: time).map({ time.timeIntervalSince($0) >= Self.settlesFor }) == true {
            change(release.id) { record in
                guard record.isDoneSince(at: time) != nil else { return }
                record.closed = ReleaseClosed(at: time, by: "Crow", reason: "Every check has a result, and none failed")
                record.closed?.tested = true
                record.endApprovals("Crow closed the release: every check has a result", by: nil, at: time) {
                    [ReleaseApproval.Kind.tests.rawValue, ReleaseApproval.Kind.reads.rawValue].contains($0.kind)
                }
            }
            log("[release] \(release.id): closed, every check has a result")
        }
    }
}

extension ReleaseRPC {
    /// The clock of these releases' later checks: on the same store, whose lock
    /// holds within one instance.
    public func schedule(_ io: ReleaseSchedule.IO) -> ReleaseSchedule { ReleaseSchedule(store: store, io: io, isOn: approving) }

    /// The path of a repo's clone in a workspace folder.
    public func clone(of repo: String) async -> String? { await planner.io.clone(repo) }
}

extension Optional {
    fileprivate func asyncMap<T>(_ body: (Wrapped) async -> T) async -> T? {
        guard let self else { return nil }
        return await body(self)
    }
}
