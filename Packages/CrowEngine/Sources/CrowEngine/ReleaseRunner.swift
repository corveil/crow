import CrowCore
import Foundation

/// Runs the failed jobs of a release's run again, or cancels that run, once the
/// operator approved it on the card (crow#2019, ADR 0046). These are the only
/// two things `crowd` asks GitHub Actions to do, and ``Call`` has no third.
///
/// Like ``ReleaseTagger``: the entry is in the record before anything is asked,
/// each approval asks once, and an answer that got lost is settled by reading
/// the run, never by asking again. That holds for a restart too.
public actor ReleaseRunner {
    /// What it can ask of GitHub.
    enum Call: Equatable {
        case rerunFailed(Int)
        case cancel(Int)

        func path(_ repo: String) -> String {
            switch self {
            case .rerunFailed(let run): "repos/\(repo)/actions/runs/\(run)/rerun-failed-jobs"
            case .cancel(let run): "repos/\(repo)/actions/runs/\(run)/cancel"
            }
        }
    }

    public struct IO: Sendable {
        /// `gh`: stdout, or a ``ReleaseError``.
        public var gh: @Sendable (_ args: [String]) async throws -> String
        public var sleep: @Sendable (_ seconds: TimeInterval) async -> Void

        public init(
            gh: @escaping @Sendable ([String]) async throws -> String, sleep: @escaping @Sendable (TimeInterval) async -> Void
        ) {
            self.gh = gh
            self.sleep = sleep
        }

        public static func live() -> IO {
            IO(gh: ReleaseWatcher.IO.live().gh, sleep: { try? await Task.sleep(for: .seconds($0)) })
        }
    }

    /// A request that got no answer may still take effect this long after it.
    static let lostFor: TimeInterval = 90
    /// Later than this after the approval, this Mac slept: what the operator
    /// saw is too old to act on.
    static let tooLate: TimeInterval = 120
    static let retry: TimeInterval = 30

    private let store: ReleaseStore
    private let watcher: ReleaseWatcher?
    private let io: IO
    private let isOn: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var stopped = false

    /// - Parameter isOn: whether the trial flag is on, read when it is needed.
    public init(
        store: ReleaseStore, watcher: ReleaseWatcher?, io: IO, isOn: @escaping @Sendable () -> Bool,
        now: @escaping @Sendable () -> Date = ReleaseRPC.wholeSeconds,
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) }
    ) {
        self.store = store
        self.watcher = watcher
        self.io = io
        self.isOn = isOn
        self.now = now
        self.log = log
    }

    // MARK: - Running

    /// Goes on after a restart: what was asked and not settled is read from
    /// GitHub. Nothing is asked again.
    public func start() {
        for record in store.transaction({ $0.records().records }) {
            guard let id = try? ReleaseID(repo: record.repo, version: record.version) else { continue }
            for action in record.actions where action.outcome == nil {
                let actionID = action.id
                switch action.kind {
                case ReleaseAction.rerun: run { await $0.settle(id, actionID, "Crow stopped before it knew whether GitHub took it") }
                case ReleaseAction.cancelRun:
                    run {
                        if $0.finish(id, actionID, ReleaseAction.CancelOutcome.asked.rawValue, "Crow stopped before it knew whether GitHub took it") {
                            await $0.watcher?.planned(id)
                        }
                    }
                default: break
                }
            }
        }
    }

    /// Nothing is asked of GitHub after this.
    public func stop() {
        stopped = true
        for task in tasks.values { task.cancel() }
    }

    /// Does what was approved. Its entry is in the record already.
    func begin(_ id: ReleaseID, _ actionID: String) {
        run { await $0.act(id, actionID) }
    }

    private func run(_ body: @escaping @Sendable (isolated ReleaseRunner) async -> Void) {
        guard !stopped else { return }
        let key = UUID()
        tasks[key] = Task {
            await body(self)
            tasks[key] = nil
        }
    }

    /// For tests: until nothing waits for an answer.
    func idle() async {
        while let task = tasks.values.first { await task.value }
    }

    // MARK: - Asking

    private func act(_ id: ReleaseID, _ actionID: String) async {
        guard let (record, action) = entry(id, actionID), let number = action.run else { return }
        let isRerun = action.kind == ReleaseAction.rerun
        let notDone = isRerun ? ReleaseAction.RerunOutcome.notDone.rawValue : ReleaseAction.CancelOutcome.notDone.rawValue
        func refuse(_ why: String) async {
            finish(id, actionID, notDone, why)
            await watcher?.planned(id)
        }

        // What the operator saw can be a minute old, and one attempt behind.
        let run: ReleaseFacts.Run
        do {
            run = try await ReleaseWatchReader(gh: io.gh).run(number, repo: id.repo)
        } catch {
            return await refuse("GitHub couldn't be read before: \(error.localizedDescription)")
        }
        if run.attempt > (action.attempt ?? 1) {
            if isRerun {
                finish(id, actionID, ReleaseAction.RerunOutcome.outside.rawValue, "Attempt \(run.attempt) is there already")
                await watcher?.planned(id)
            } else {
                await refuse("The run was started again meanwhile")
            }
            return
        }
        if isRerun {
            guard run.isDone else { return await refuse("The run hasn't ended") }
            guard run.conclusion != "success" else { return await refuse("The run passed, so it has no failed job") }
        } else {
            guard !run.isDone else {
                finish(id, actionID, ReleaseAction.CancelOutcome.tooLate.rawValue, "The run had ended already")
                await watcher?.planned(id)
                return
            }
            if deployStarted(run, record) {
                finish(id, actionID, ReleaseAction.CancelOutcome.tooLate.rawValue, "The deploy job had started, so nothing was cancelled")
                await watcher?.planned(id)
                return
            }
        }
        guard !stopped else { return }
        if let why = lastLook(id, action) { return await refuse(why) }

        do {
            try await ask(isRerun ? .rerunFailed(number) : .cancel(number), id.repo)
            if isRerun {
                finish(id, actionID, ReleaseAction.RerunOutcome.started.rawValue, nil)
            } else {
                finish(id, actionID, ReleaseAction.CancelOutcome.asked.rawValue, nil)
            }
            await watcher?.planned(id)
        } catch {
            let said = error.localizedDescription
            if !isRerun, Self.status(said) == 409 {
                // GitHub's answer for a run that can't be cancelled any more.
                finish(id, actionID, ReleaseAction.CancelOutcome.tooLate.rawValue, "GitHub said no: \(said)")
                await watcher?.planned(id)
            } else if Self.isRefusal(said) {
                await refuse("GitHub said no: \(said)")
            } else if isRerun {
                log("[release] running \(id) again gave no clear answer: \(said)")
                await settle(id, actionID, "GitHub didn't take it. \(said)")
            } else {
                // Taken or not, the run says how it ends.
                finish(id, actionID, ReleaseAction.CancelOutcome.asked.rawValue, "It gave no clear answer: \(said)")
                await watcher?.planned(id)
            }
        }
    }

    private func ask(_ call: Call, _ repo: String) async throws {
        log("[release] asking GitHub: POST \(call.path(repo))")
        _ = try await io.gh(["api", "--method", "POST", call.path(repo)])
    }

    /// Why it isn't asked after all, as things are now; nil when it is.
    private func lastLook(_ id: ReleaseID, _ action: ReleaseAction) -> String? {
        guard isOn() else { return "The trial was turned off" }
        guard (-5...Self.tooLate).contains(now().timeIntervalSince(action.startedAt)) else {
            return "The approval was too old by the time Crow could act on it, as after sleep. Approve it again"
        }
        guard action.kind == ReleaseAction.rerun else { return nil }
        return store.transaction { store in
            guard let record = try? store.record(id) else { return "Its record can't be read" }
            let locks = ReleaseLane(store, now: now()).locks(for: record)
            return locks.isEmpty ? nil : locks.map(\.words).joined(separator: ". ")
        }
    }

    private func deployStarted(_ run: ReleaseFacts.Run, _ record: ReleaseRecord) -> Bool {
        let recipe = store.transaction { try? $0.recipe(record.repo)?.current?.recipe }
        guard case .githubJob(_, let name)? = recipe?.deploy, let job = run.jobs.last(where: { $0.name == name }) else { return false }
        return job.status == "in_progress" || (job.status == "completed" && job.ran)
    }

    /// The HTTP status `gh` ends its error with.
    static func status(_ said: String) -> Int? {
        said.range(of: #"HTTP \d{3}"#, options: .regularExpression).flatMap { Int(said[$0].dropFirst(5)) }
    }

    /// GitHub answered, and did nothing. A timeout on its side is no answer.
    static func isRefusal(_ said: String) -> Bool { status(said).map { (400..<500).contains($0) && $0 != 408 } ?? false }

    // MARK: - How it ended

    /// Reads the run until its attempt went up, or it is too late for that.
    private func settle(_ id: ReleaseID, _ actionID: String, _ otherwise: String) async {
        while !stopped {
            guard let (_, action) = entry(id, actionID), let number = action.run else { return }
            do {
                let run = try await ReleaseWatchReader(gh: io.gh).run(number, repo: id.repo, withJobs: false)
                if run.attempt > (action.attempt ?? 1) {
                    finish(id, actionID, ReleaseAction.RerunOutcome.started.rawValue, "GitHub gave no clear answer, and attempt \(run.attempt) is there")
                    await watcher?.planned(id)
                    return
                }
                if !(0..<Self.lostFor).contains(now().timeIntervalSince(action.startedAt)) {
                    finish(id, actionID, ReleaseAction.RerunOutcome.notDone.rawValue, otherwise)
                    await watcher?.planned(id)
                    return
                }
                await io.sleep(5)
            } catch {
                log("[release] whether \(id) runs again isn't known yet: \(error.localizedDescription)")
                await io.sleep(Self.retry)
            }
        }
    }

    /// The record and its action, while how that ended isn't known.
    private func entry(_ id: ReleaseID, _ actionID: String) -> (ReleaseRecord, ReleaseAction)? {
        guard !stopped, let record = try? store.transaction({ try $0.record(id) }),
              let action = record.actions.first(where: { $0.id == actionID }), action.outcome == nil else { return nil }
        return (record, action)
    }

    /// False when it couldn't be written. The next start settles it then.
    @discardableResult
    private func finish(_ id: ReleaseID, _ actionID: String, _ outcome: String, _ detail: String?) -> Bool {
        do {
            try store.transaction { store in
                guard var record = try store.record(id), let index = record.actions.firstIndex(where: { $0.id == actionID }),
                      record.actions[index].outcome == nil else { return }
                record.actions[index].outcome = outcome
                record.actions[index].detail = detail
                record.actions[index].finishedAt = now()
                let action = record.actions[index]
                let what = action.kind == ReleaseAction.rerun ? "Running the failed jobs of \(id) again" : "Cancelling the run of \(id)"
                record.tell(
                    "\(what): \(ReleaseApprovals.words(action))\(detail.map { ". \($0)" } ?? ""). Don't run or cancel anything yourself: the card asks the operator.",
                    at: now())
                try store.save(record)
                // Nothing came of it, and a later release may have been tagged.
                if isOn() { try ReleaseHandOn.run(id, in: store, now: now()) }
            }
            log("[release] \(id): \(actionID): \(outcome)\(detail.map { ". \($0)" } ?? "")")
            return true
        } catch {
            log("[release] how \(actionID) of \(id) ended can't be written: \(error.localizedDescription)")
            return false
        }
    }
}
