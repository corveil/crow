import CrowCore
import CrowPersistence
import Foundation

// Manager job runs on the SDK runtime (crow#1980).
//
// An SDK Manager has no terminal to type into and no idle state to guess an
// end from. Like a repo job's SDK run (`SDKJobRunner`), each prompt is one
// queued turn with an id known before it is sent: prompt n carries the command
// id `job:<run>:<n>`, and a fresh Manager's first prompt is its brief
// (`seed:<session>`). The next prompt goes out once the last one's turn
// completed, and the run ends with the last turn.
//
// crowd keeps a file per run while it is under way. After a restart the run
// goes on from the first prompt the event store has neither a turn nor a
// receipt for, so none is sent twice.

/// crowd's record of one Manager job run on the SDK, in its own data folder.
struct ManagerSDKRun: Codable, Equatable, Sendable {
    var runID = UUID()
    var jobID: UUID
    var jobName: String
    var sessionID: UUID
    /// The job's prompts as the run started with them.
    var prompts: [String]
    var startedAt: Date
    var manual: Bool
    var shared: Bool
    /// What the run's record says about how it started.
    var detail: String?
    var waitedSeconds: Int?
    /// A fresh Manager's workspace: its first prompt went in as its brief.
    /// Nil for a run into a Manager that was already there.
    var seededIn: UUID?
    /// The Manager that is gone which this run's fresh one replaces, and the
    /// fresh one's workspace name. The jobs move only once it took its brief,
    /// so a restart before then has to know.
    var replacing: UUID?
    var workspace: String?

    /// The command id prompt `index` (from 0) goes under.
    func commandID(_ index: Int) -> String {
        index == 0 && seededIn != nil
            ? ManagerSessionController.seedCommandID(sessionID)
            : SDKJobRunner.commandID(session: runID, index: index)
    }

    func messageUUID(_ index: Int) -> UUID { AgentRuntimeRecoveryPolicy.messageUUID(for: commandID(index)) }

    /// The turn prompt `index` opens (see ``SDKJobRunner/turn(_:in:)``).
    func turnID(_ index: Int) -> String {
        AgentRuntimeID.turn(userMessageUUID: messageUUID(index).uuidString.lowercased())
    }

    /// The run's record while its turns are still to come.
    var record: JobRunRecord {
        JobRunRecord(
            at: startedAt, outcome: .sent, sessionID: sessionID, waitedSeconds: waitedSeconds, detail: detail,
            manual: manual, running: true)
    }

    func url(in folder: URL) -> URL { folder.appendingPathComponent("\(runID.uuidString).json") }

    func write(in folder: URL) throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: url(in: folder), options: .atomic)
    }

    static func all(in folder: URL) -> [ManagerSDKRun] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }.compactMap { url in
            do {
                return try JSONDecoder().decode(ManagerSDKRun.self, from: Data(contentsOf: url))
            } catch {
                CrowLog.info("[JobScheduler] dropping an unreadable Manager run record (\(url.lastPathComponent)): \(error)")
                try? FileManager.default.removeItem(at: url)
                return nil
            }
        }
    }
}

extension ManagerJobRunner {
    /// How often a prompt whose answer never came is sent again, in all. Each
    /// try carries the same id, so the runner applies it once.
    nonisolated static let deliveryAttempts = 3
    nonisolated static let deliveryRetryGap: TimeInterval = 2
    /// How many times a run waits for a fresh Manager's launch, each bounded by
    /// `ManagerSDKTiming.launchWait`.
    nonisolated static let launchWaits = 3
    /// How many polls a resumed shared run waits for its job's definition.
    nonisolated static let definitionPolls = 20
    /// A run older than this sends no more prompts after a restart, as a repo
    /// job's isn't resumed either (`SDKJobRunner.maxWatchDuration`).
    nonisolated static let resumeLimit: TimeInterval = 12 * 3600

    // MARK: - Sending

    /// Send prompt `index` of `run` as one queued turn, and record that the
    /// runner took it. Throws when it didn't.
    func deliver(_ run: ManagerSDKRun, index: Int) async throws {
        var text = run.prompts[index]
        if index == 0, let workspaceID = run.seededIn {
            text = brief(workspaceID, Self.freshManagerPrompt(text, jobName: run.jobName))
        }
        var attempt = 1
        while true {
            do {
                try await sendToSDK(run.sessionID, text, run.messageUUID(index))
                break
            } catch AgentInputError.notDelivered(let why) {
                // The answer never came: the runner may have it.
                if await isTaken(run, index) { break }
                guard attempt < Self.deliveryAttempts else { throw AgentInputError.notDelivered(why) }
                attempt += 1
                await io.sleep(Self.deliveryRetryGap)
            }
        }
        do {
            try await sdk()?.recordTaken(session: run.sessionID, commandID: run.commandID(index))
        } catch {
            // Its turn records it too, once the runner reports it.
            CrowLog.info("[JobScheduler] Job '\(run.jobName)': prompt \(index + 1)'s receipt wasn't stored: \(error)")
        }
    }

    private func isTaken(_ run: ManagerSDKRun, _ index: Int) async -> Bool {
        do {
            return try await sdk()?.isTaken(
                session: run.sessionID, commandID: run.commandID(index), turnID: run.turnID(index)) ?? false
        } catch {
            CrowLog.info("[JobScheduler] Job '\(run.jobName)': reading its prompts' receipts failed: \(error)")
            return false
        }
    }

    /// Whether `error` clears on its own: the Manager opened a request, or its
    /// runner dropped, between the readiness check and the send.
    nonisolated static func isTransient(_ error: Error) -> Bool {
        switch error {
        case AgentInputError.requestPending, AgentInputError.runnerDetached: true
        default: false
        }
    }

    // MARK: - Following a run

    /// Follow `run` to its end: send each prompt that hasn't gone in yet once
    /// the turn before it completed, then report how the run ended. It holds
    /// its Manager (`claim`) until then. `sending: false`: the run is too old
    /// to send anything more, so it ends at the first prompt that didn't go in.
    func follow(
        _ run: ManagerSDKRun, job: JobConfig, claim token: UUID, state: RestoredState? = nil, sending: Bool = true
    ) {
        Task { @MainActor in
            let end = await self.finish(run, job: job, holding: token, sending: sending)
            // crowd is shutting down: the run's file stays for the next one.
            guard self.sdk() != nil else { return }
            CrowLog.info("[JobScheduler] Job '\(run.jobName)': its run in \(run.sessionID.uuidString) "
                + (end.failed ? "failed" : "ended") + (end.detail.map { ": \($0)" } ?? ""))
            self.release(run.sessionID, token: token)
            self.onRunEnded(run, end)
            self.forget(run)
            if let state { await self.saveState(state, jobID: run.jobID, jobName: run.jobName) }
        }
    }

    private func finish(
        _ run: ManagerSDKRun, job: JobConfig, holding token: UUID, sending: Bool
    ) async -> JobRunEnd {
        let total = run.prompts.count
        for index in run.prompts.indices {
            if !(await isTaken(run, index)) {
                guard sending else {
                    return JobRunEnd(at: Date(), failed: true, detail: Self.followUpFailure(
                        number: index + 1, of: total, why: "Crow was stopped for too long in the middle of the run"))
                }
                if let end = await send(run, index: index, job: job, holding: token) { return end }
            }
            switch await waitForTurn(run, index: index) {
            case .ended(let turn):
                switch turn.outcome {
                case .completed: continue
                case .failed, .interrupted, .inProgress:
                    return SDKJobRunner.end(
                        ofPrompt: index + 1, of: total, stopped: turn.outcome == .interrupted, failure: turn.failure,
                        at: Date())
                }
            case .gaveUp(let why):
                return JobRunEnd(
                    at: Date(), failed: true, detail: "Prompt \(index + 1) of \(total)'s turn didn't finish: \(why).")
            }
        }
        return JobRunEnd(at: Date())
    }

    /// Send prompt `index` once the Manager can take it. Nil when it went in,
    /// else how the run ends.
    private func send(_ run: ManagerSDKRun, index: Int, job: JobConfig, holding token: UUID) async -> JobRunEnd? {
        // Withdrawn before its first prompt, the run did nothing: `skipped`,
        // as in a terminal, so it doesn't end a failure streak.
        func notSent(_ why: String, failed: Bool) -> JobRunEnd {
            JobRunEnd(at: Date(), failed: failed, skipped: !failed && index == 0, detail: Self.followUpFailure(
                number: index + 1, of: run.prompts.count, why: why))
        }
        // After a restart, a shared job's definition may not be fetched yet.
        for _ in 0..<Self.definitionPolls where run.shared && currentJob(run.jobID) == nil {
            await io.sleep(busyPoll)
        }
        for _ in 0..<Self.deliveryAttempts {
            switch await waitForReady(run.sessionID, job: job, manual: run.manual, holding: token) {
            case .withdrawn(let why): return notSent(why, failed: false)
            case .gaveUp(let why): return notSent(why, failed: true)
            case .ready(.terminal): return notSent("The Manager moved to a terminal", failed: true)
            case .ready(.sdk): break
            }
            do {
                try await deliver(run, index: index)
                return nil
            } catch where Self.isTransient(error) {
                await io.sleep(busyPoll)
            } catch {
                return notSent(Self.sentence(error), failed: true)
            }
        }
        return notSent("The Manager kept refusing it", failed: true)
    }

    private enum TurnWait {
        case ended(SDKJobTurnResult)
        case gaveUp(String)
    }

    /// Poll the event store until prompt `index`'s turn ends. A turn waiting on
    /// the operator's answer keeps the run waiting; it is never answered here.
    private func waitForTurn(_ run: ManagerSDKRun, index: Int) async -> TurnWait {
        var waited: TimeInterval = 0
        while waited <= Self.followUpWaitLimit {
            guard let sdk = sdk() else { return .gaveUp("Crow stopped following it") }
            do {
                let turn = try await sdk.result(session: run.sessionID, turnID: run.turnID(index))
                if turn.outcome != .inProgress { return .ended(turn) }
            } catch {
                CrowLog.info("[JobScheduler] Job '\(run.jobName)': reading its turn failed, trying again: \(error)")
            }
            guard let session = manager(run.sessionID) else { return .gaveUp("The Manager session no longer exists") }
            guard session.agentRuntime == .sdk else { return .gaveUp("the Manager moved to a terminal") }
            await io.sleep(busyPoll)
            waited += busyPoll
        }
        let now = manager(run.sessionID).flatMap { agentState(of: $0) }.map(Self.describe) ?? "busy"
        return .gaveUp("the Manager was still \(now) after \(Self.minutes(waited))")
    }

    // MARK: - A crowd restart

    /// Go on with the runs a previous crowd was following. The scheduler calls
    /// this once, on its first tick, before any job fires: a run crowd stopped
    /// in before it was recorded is recorded here, so its slot isn't run again.
    /// Returns the Managers whose shared state those runs will save.
    func resumeRuns(devRoot: String) -> Set<UUID> {
        guard sdk() != nil else { return [] }
        var saving: Set<UUID> = []
        for run in ManagerSDKRun.all(in: runsDirectory) {
            // Stopped while it was opening a Manager in place of one that is
            // gone: that Manager is there, so the jobs move to it now.
            if let gone = run.replacing, let workspace = run.workspace,
               manager(gone) == nil, manager(run.sessionID) != nil {
                replace(gone, with: run.sessionID, workspace: workspace)
            }
            // The job as it is now, or was: with it deleted, the rest of its
            // prompts stay unsent. A shared one may not be fetched yet.
            var job = JobConfig(
                id: run.jobID, name: run.jobName, workspace: "", repo: "", prompts: run.prompts,
                schedule: .interval(seconds: 86400), target: .newManager, shared: run.shared)
            if let current = currentJob(run.jobID) { job = current }
            // Pointed at another Manager meanwhile: the rest stays unsent too.
            if case .manager(let target) = job.target, target != run.sessionID {
                job.target = .manager(sessionID: run.sessionID)
            }
            // Its Manager was never made, or was deleted since. The run ends
            // as failed if it was recorded; if not, its slot is still due.
            guard manager(run.sessionID) != nil else {
                onRunEnded(run, JobRunEnd(at: Date(), failed: true, detail: "The Manager session no longer exists."))
                forget(run)
                continue
            }
            CrowLog.info("[JobScheduler] Job '\(run.jobName)': its run in Manager \(run.sessionID.uuidString) "
                + "was cut off by a restart; going on with it")
            onRunResumed(run)
            let state = run.shared ? resumedState(run.sessionID, devRoot: devRoot) : nil
            if state != nil { saving.insert(run.sessionID) }
            follow(run, job: job, claim: claim(run.sessionID, for: job), state: state,
                   sending: Date().timeIntervalSince(run.startedAt) < Self.resumeLimit)
        }
        return saving
    }

    func remember(_ run: ManagerSDKRun) {
        do {
            try run.write(in: runsDirectory)
        } catch {
            // The run goes on; only a restart in the middle would lose it.
            CrowLog.info("[JobScheduler] Job '\(run.jobName)': its run record wasn't written: \(error)")
        }
    }

    func forget(_ run: ManagerSDKRun) {
        try? FileManager.default.removeItem(at: run.url(in: runsDirectory))
    }

    // MARK: - A fresh Manager's launch

    /// Whether a fresh SDK Manager took its brief: nil once it did, or when it
    /// went back to a terminal (its own check says whether it was seeded
    /// there), else why not.
    func awaitSeed(_ sessionID: UUID) async -> String? {
        for _ in 0..<Self.launchWaits {
            let outcome = await awaitLaunch(sessionID)
            guard manager(sessionID)?.agentRuntime == .sdk else { return nil }
            switch outcome {
            case .running(seeded: true)?, .movedToTerminal?: return nil
            case .running?: return "its SDK runner didn't acknowledge it"
            case .failed(let why)?: return why
            case nil:
                // Still launching, or done before this looked.
                let seed = ManagerSessionController.seedCommandID(sessionID)
                let turn = AgentRuntimeID.turn(userMessageUUID:
                    AgentRuntimeRecoveryPolicy.messageUUID(for: seed).uuidString.lowercased())
                if (try? await sdk()?.isTaken(session: sessionID, commandID: seed, turnID: turn)) == true { return nil }
            }
        }
        return "its SDK runner hadn't acknowledged it yet"
    }

    // MARK: - A Manager that is gone

    /// Hold other runs aimed at `gone` while this one opens its replacement.
    /// Returns the replacement another run already opened, or nil when it is
    /// the caller's to open; the caller then calls `finishReplacing`.
    func replacement(for gone: UUID) async -> (id: UUID, workspace: String)? {
        while true {
            if let new = replacements[gone], manager(new.id) != nil { return new }
            guard replacing[gone] != nil else {
                replacing[gone] = []
                return nil
            }
            await withCheckedContinuation { replacing[gone]?.append($0) }
        }
    }

    /// `new` stands in for `gone` from now on: every job aimed at `gone` moves.
    func replace(_ gone: UUID, with new: UUID, workspace: String) {
        replacements[gone] = (new, workspace)
        onManagerReplaced(gone, new, workspace)
    }

    func finishReplacing(_ gone: UUID) {
        for waiter in replacing.removeValue(forKey: gone) ?? [] { waiter.resume() }
    }
}
