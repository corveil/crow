import Foundation
import Testing
import CrowCore
import CrowPersistence
@testable import CrowEngine

/// Jobs that target a Manager (CROW-1606): the scheduler types the prompts
/// into the Manager's agent terminal — no repo, worktree, branch or job
/// session — and its run history says whether it sent, waited, or skipped.
@Suite("Manager jobs")
@MainActor
struct ManagerJobSchedulerTests {
    @MainActor
    final class Recorder {
        var sent: [(terminal: UUID, text: String)] = []
        var sleeps: [TimeInterval] = []
        var runs: [(job: UUID, record: JobRunRecord, advances: Bool)] = []
        var paneCommand = "claude"
        var failSend = false
        /// What the Manager's composer holds, and what it held at each send.
        var composer: ClaudeComposer.State = .empty
        var composerAtSend: [ClaudeComposer.State] = []
        /// Called after each sleep with the number of sleeps so far.
        var afterSleep: (Int) -> Void = { _ in }
        /// Park every prompt-gap sleep until `releaseGaps()`, so a run keeps
        /// its claim on the Manager while the test acts.
        var holdGaps = false
        var parked: [CheckedContinuation<Void, Never>] = []

        func releaseGaps() {
            holdGaps = false
            let waiting = parked
            parked = []
            for continuation in waiting { continuation.resume() }
        }
    }

    struct Fixture {
        let scheduler: JobScheduler
        let appState: AppState
        let manager: Session
        let terminal: SessionTerminal
        let recorder: Recorder
        let root: URL
    }

    /// `primary`: the Manager is the primary (crow#1805). `lockFlag`: write
    /// a config.json with `deterministicDispatch.enabled` set so.
    private func fixture(primary: Bool = false, lockFlag: Bool? = nil) throws -> Fixture {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1606-manager-jobs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let lockFlag {
            var config = AppConfig()
            config.deterministicDispatch.enabled = lockFlag
            try ConfigStore.saveConfig(config, devRoot: root.path)
        }
        let appState = AppState()
        let store = JSONStore(directory: root.appendingPathComponent("store"))
        let service = SessionService(store: store, appState: appState)
        let manager = Session(
            id: primary ? AppState.managerSessionID : UUID(),
            name: "brief", status: .active, kind: .manager, agentKind: .claudeCode)
        // A Manager's agent pane: unmanaged, with the agent as its command.
        let terminal = SessionTerminal(sessionID: manager.id, cwd: root.path, command: "claude", isManaged: false)
        appState.sessions = [manager]
        appState.terminals[manager.id] = [terminal]
        let recorder = Recorder()
        let io = ManagerJobIO(
            paneCommands: { [recorder] in
                Dictionary(uniqueKeysWithValues: appState.terminals.values.flatMap { $0 }
                    .map { ($0.id, recorder.paneCommand) })
            },
            send: { [recorder] terminal, text in
                if recorder.failSend { throw CocoaError(.fileWriteUnknown) }
                recorder.sent.append((terminal.id, text))
                recorder.composerAtSend.append(recorder.composer)
            },
            sleep: { [recorder] seconds in
                recorder.sleeps.append(seconds)
                recorder.afterSleep(recorder.sleeps.count)
                if recorder.holdGaps, seconds == Self.promptGap {
                    await withCheckedContinuation { recorder.parked.append($0) }
                }
            },
            composer: { [recorder] _ in recorder.composer })
        let scheduler = JobScheduler(appState: appState, sessionService: service, managerIO: io)
        scheduler.devRootProvider = { root.path }
        scheduler.onJobRun = { [recorder] id, record, advances in recorder.runs.append((id, record, advances)) }
        return Fixture(scheduler: scheduler, appState: appState, manager: manager, terminal: terminal,
                       recorder: recorder, root: root)
    }

    /// The runner's defaults: a busy Manager is polled every 15s, and a run
    /// pauses 20s after each prompt.
    static let busyPoll: TimeInterval = 15
    static let promptGap: TimeInterval = 20

    /// A due Manager job: created ten minutes ago on a five-minute interval.
    private func dueJob(
        _ target: JobTarget, prompts: [String] = ["Reply with the word ok."], interval: Int = 300,
        workspace: String = "", name: String = "manager-job check"
    ) -> JobConfig {
        JobConfig(
            name: name, workspace: workspace, repo: "", prompts: prompts,
            schedule: .interval(seconds: interval), target: target,
            createdAt: Date().addingTimeInterval(-600))
    }

    private func tickAndWait(_ f: Fixture, jobs: [JobConfig]) async {
        f.scheduler.jobsProvider = { jobs }
        for task in f.scheduler.tick() { await task.value }
    }

    /// Let detached follow-up deliveries run (their sleeps are stubbed out).
    private func settle(until done: () -> Bool) async {
        for _ in 0..<200 where !done() { await Task.yield() }
    }

    // MARK: - The locked primary (crow#1805)

    @Test func aScheduledRunIntoTheLockedPrimaryIsSkippedWithARecord() async throws {
        let f = try fixture(primary: true, lockFlag: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let job = dueJob(.manager(sessionID: AppState.managerSessionID))

        await tickAndWait(f, jobs: [job])

        #expect(f.recorder.sent.isEmpty)
        let run = try #require(f.recorder.runs.first)
        #expect(run.record.outcome == .skipped)
        #expect(run.record.detail?.contains("deterministicDispatch.enabled") == true)
        #expect(run.record.sessionID == AppState.managerSessionID)
    }

    @Test func aManualRunIntoTheLockedPrimaryIsRefused() async throws {
        let f = try fixture(primary: true, lockFlag: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let job = dueJob(.manager(sessionID: AppState.managerSessionID))
        f.scheduler.jobsProvider = { [job] }

        await #expect(throws: JobScheduler.RunNowError.primaryManagerLocked) {
            _ = try await f.scheduler.runNowReporting(job.id)
        }
        #expect(f.recorder.sent.isEmpty)
        #expect(f.recorder.runs.first?.record.outcome == .skipped)
    }

    @Test func aRunIntoThePrimaryGoesInWithTheFlagOff() async throws {
        let f = try fixture(primary: true, lockFlag: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        await tickAndWait(f, jobs: [dueJob(.manager(sessionID: AppState.managerSessionID))])
        #expect(f.recorder.sent.map(\.terminal) == [f.terminal.id])
        #expect(f.recorder.runs.first?.record.outcome == .sent)
    }

    @Test func theLockLeavesAnExtraManagersJobsAlone() async throws {
        let f = try fixture(primary: false, lockFlag: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        await tickAndWait(f, jobs: [dueJob(.manager(sessionID: f.manager.id))])
        #expect(f.recorder.sent.map(\.terminal) == [f.terminal.id])
    }

    // MARK: - Firing on schedule

    @Test func aDueManagerJobSendsItsPromptWithNoWorktreeOrSession() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let job = dueJob(.manager(sessionID: f.manager.id))

        await tickAndWait(f, jobs: [job])

        #expect(f.recorder.sent.map(\.terminal) == [f.terminal.id])
        #expect(f.recorder.sent.map(\.text) == ["Reply with the word ok.\n"])
        // No job session, worktree or terminal was created.
        #expect(f.appState.sessions.map(\.id) == [f.manager.id])
        #expect(f.appState.worktrees.isEmpty)
        #expect(f.appState.terminals.values.flatMap { $0 }.map(\.id) == [f.terminal.id])
        // One record: sent, to the Manager, on schedule, no wait.
        let run = try #require(f.recorder.runs.first)
        #expect(f.recorder.runs.count == 1)
        #expect(run.job == job.id)
        #expect(run.advances)
        #expect(run.record.outcome == .sent)
        #expect(run.record.sessionID == f.manager.id)
        #expect(run.record.waitedSeconds == nil)
        #expect(!run.record.manual)
        // No busy polls: the run's only pause is the one after its prompt,
        // before it lets go of the Manager.
        #expect(!f.recorder.sleeps.contains(Self.busyPoll))
        await settle { !f.scheduler.managerJobs.isClaimed(f.manager.id) }
        #expect(!f.scheduler.managerJobs.isClaimed(f.manager.id))
    }

    @Test func aJobThatIsNotDueDoesNothing() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var job = dueJob(.manager(sessionID: f.manager.id))
        job.lastRunAt = Date()

        await tickAndWait(f, jobs: [job])

        #expect(f.recorder.sent.isEmpty)
        #expect(f.recorder.runs.isEmpty)
    }

    /// Prompts after the first go in once the Manager is idle again.
    @Test func laterPromptsWaitForTheManagerToFinishTheFirst() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let hook = f.appState.hookState(for: f.manager.id)
        let job = dueJob(.manager(sessionID: f.manager.id), prompts: ["first", "  ", "second"])
        // The first prompt starts a turn; it ends two polls later.
        f.recorder.afterSleep = { count in
            if count == 1 { hook.activityState = .working }
            if count == 3 { hook.activityState = .done }
        }

        await tickAndWait(f, jobs: [job])
        await settle { f.recorder.sent.count == 2 }

        #expect(f.recorder.sent.map(\.text) == ["first\n", "second\n"])
        // The prompt gap, two busy polls before the Manager was idle, one
        // settle poll, then the gap after the last prompt before the run
        // lets go of it.
        #expect(f.recorder.sleeps == [Self.promptGap, Self.busyPoll, Self.busyPoll, Self.busyPoll, Self.promptGap])
        #expect(f.recorder.runs.count == 1)
        #expect(!f.scheduler.managerJobs.isClaimed(f.manager.id))
    }

    // MARK: - Firing into a busy Manager

    @Test func aBusyManagerIsWaitedForThenSent() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let hook = f.appState.hookState(for: f.manager.id)
        hook.activityState = .working
        f.recorder.afterSleep = { count in if count == 2 { hook.activityState = .done } }
        let job = dueJob(.manager(sessionID: f.manager.id))

        await tickAndWait(f, jobs: [job])

        #expect(f.recorder.sent.map(\.text) == ["Reply with the word ok.\n"])
        let run = try #require(f.recorder.runs.first)
        #expect(run.record.outcome == .sent)
        // Two busy polls, then one settle poll once it read idle.
        #expect(run.record.waitedSeconds == 45)
        #expect(run.advances)
    }

    @Test func aManagerStillBusyAfterTheWaitIsSkipped() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.appState.hookState(for: f.manager.id).activityState = .working
        // A one-minute interval caps the wait at one minute.
        let job = dueJob(.manager(sessionID: f.manager.id), interval: 60)

        await tickAndWait(f, jobs: [job])

        #expect(f.recorder.sent.isEmpty)
        #expect(f.recorder.sleeps == [15, 15, 15, 15])
        let run = try #require(f.recorder.runs.first)
        #expect(f.recorder.runs.count == 1)
        #expect(run.record.outcome == .skipped)
        #expect(run.record.waitedSeconds == 60)
        #expect(run.record.sessionID == f.manager.id)
        #expect(run.record.detail?.contains("working on a turn") == true)
        // The slot is used up: the job isn't due again until its next interval.
        #expect(run.advances)
    }

    /// A permission prompt is the operator's to answer; the job must not
    /// type into it.
    @Test func aPendingPermissionPromptCountsAsBusy() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.appState.hookState(for: f.manager.id).activityState = .waiting
        f.appState.hookState(for: f.manager.id).pendingNotification = HookNotification(
            message: "Allow Bash?", notificationType: "permission_prompt")
        let job = dueJob(.manager(sessionID: f.manager.id), interval: 15)

        await tickAndWait(f, jobs: [job])

        #expect(f.recorder.sent.isEmpty)
        #expect(f.recorder.runs.first?.record.outcome == .skipped)
    }

    /// `crow job run` / Run now doesn't wait: it fails at once, records the
    /// skip, and leaves the schedule alone.
    @Test func aManualRunIntoABusyManagerFailsWithoutWaiting() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.appState.hookState(for: f.manager.id).activityState = .working
        let job = dueJob(.manager(sessionID: f.manager.id))
        f.scheduler.jobsProvider = { [job] }

        await #expect(throws: JobScheduler.RunNowError.managerBusy(.working)) {
            _ = try await f.scheduler.runNowReporting(job.id)
        }

        #expect(f.recorder.sent.isEmpty)
        #expect(f.recorder.sleeps.isEmpty)
        let run = try #require(f.recorder.runs.first)
        #expect(run.record.outcome == .skipped)
        #expect(run.record.manual)
        #expect(!run.advances)
    }

    @Test func aManualRunIntoAnIdleManagerReturnsTheManager() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let job = dueJob(.manager(sessionID: f.manager.id))
        f.scheduler.jobsProvider = { [job] }

        let result = try await f.scheduler.runNowReporting(job.id)

        #expect(result.sessionID == f.manager.id)
        #expect(result.terminalID == f.terminal.id)
        #expect(f.recorder.runs.first?.record.outcome == .sent)
        #expect(f.recorder.runs.first?.advances == true)
    }

    // MARK: - One run at a time per Manager

    /// Two jobs aimed at one idle Manager fall due in the same tick. The
    /// Manager still reads idle after the first paste (its hook hasn't
    /// flipped yet), but only one job types into it: the other counts it as
    /// busy, waits, and skips. Once the first run lets go, the other sends.
    @Test func twoJobsForOneManagerTakeTurns() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.recorder.holdGaps = true
        let a = dueJob(.manager(sessionID: f.manager.id), interval: 60, name: "release review")
        let b = dueJob(.manager(sessionID: f.manager.id), interval: 60, name: "backlog brief")

        await tickAndWait(f, jobs: [a, b])

        #expect(f.recorder.sent.count == 1)
        let sent = try #require(f.recorder.runs.first { $0.record.outcome == .sent })
        let skipped = try #require(f.recorder.runs.first { $0.record.outcome == .skipped })
        #expect(f.recorder.runs.count == 2)
        let sender = sent.job == a.id ? a : b
        #expect(skipped.job != sent.job)
        #expect(skipped.record.detail == "The Manager was still taking the prompts of job '\(sender.name)' after 1m; nothing was sent.")
        #expect(skipped.record.waitedSeconds == 60)
        #expect(skipped.advances)

        // The first run lets go after its prompt gap; the other job can send.
        f.recorder.releaseGaps()
        await settle { !f.scheduler.managerJobs.isClaimed(f.manager.id) }
        let other = skipped.job == a.id ? a : b
        f.scheduler.jobsProvider = { [a, b] }
        _ = try await f.scheduler.runNowReporting(other.id)
        #expect(f.recorder.sent.count == 2)
        await settle { !f.scheduler.managerJobs.isClaimed(f.manager.id) }
    }

    /// A multi-prompt run holds its Manager until its last prompt is in, so
    /// the job's next run can't interleave with it.
    @Test func aJobsNextRunWaitsForItsPreviousRunsPrompts() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.recorder.holdGaps = true
        let job = dueJob(.manager(sessionID: f.manager.id), prompts: ["first", "second"])

        await tickAndWait(f, jobs: [job])
        #expect(f.recorder.sent.map(\.text) == ["first\n"])

        let busy = "taking the prompts of this job's previous run"
        await #expect(throws: JobScheduler.RunNowError.managerNotReady(busy)) {
            _ = try await f.scheduler.runNowReporting(job.id)
        }
        let second = try #require(f.recorder.runs.last)
        #expect(second.record.outcome == .skipped)
        #expect(second.record.manual)
        #expect(second.record.detail == "The Manager was \(busy); nothing was sent.")

        f.recorder.releaseGaps()
        await settle { !f.scheduler.managerJobs.isClaimed(f.manager.id) }
        #expect(f.recorder.sent.map(\.text) == ["first\n", "second\n"])
        #expect(!f.scheduler.managerJobs.isClaimed(f.manager.id))
    }

    // MARK: - Failures

    /// No workspace to open another in. With one, see the tests below.
    @Test func aDeletedManagerFailsTheRun() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let job = dueJob(.manager(sessionID: UUID()))

        await tickAndWait(f, jobs: [job])

        #expect(f.recorder.sent.isEmpty)
        let run = try #require(f.recorder.runs.first)
        #expect(run.record.outcome == .failed)
        #expect(run.record.detail?.contains("no longer exists") == true)
        #expect(run.advances)
    }

    @Test func aManagerWhoseAgentExitedFailsTheRun() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.recorder.paneCommand = "zsh"
        let job = dueJob(.manager(sessionID: f.manager.id))

        await tickAndWait(f, jobs: [job])

        #expect(f.recorder.sent.isEmpty)
        #expect(f.recorder.runs.first?.record.outcome == .failed)
        #expect(f.recorder.runs.first?.record.detail?.contains("isn't running") == true)
    }

    @Test func aPasteThatFailsIsRecorded() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.recorder.failSend = true
        let job = dueJob(.manager(sessionID: f.manager.id))

        await tickAndWait(f, jobs: [job])

        #expect(f.recorder.runs.first?.record.outcome == .failed)
        #expect(f.recorder.runs.first?.record.detail?.contains("did not reach") == true)
    }

    // MARK: - A job withdrawn while its run waits

    enum Withdrawal: String, CaseIterable, Sendable {
        case deleted, disabled, retargeted
    }

    /// The operator deletes, disables or retargets the job while its run is
    /// waiting out a busy Manager. When the Manager comes free, the run
    /// types nothing into it, and the history says why.
    @Test(arguments: Withdrawal.allCases)
    func aJobWithdrawnWhileItsRunWaitsSendsNothing(_ change: Withdrawal) async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let hook = f.appState.hookState(for: f.manager.id)
        hook.activityState = .working
        let job = dueJob(.manager(sessionID: f.manager.id))
        var jobs = [job]
        f.recorder.afterSleep = { count in
            guard count == 2 else { return }
            switch change {
            case .deleted: jobs = []
            case .disabled: jobs[0].enabled = false
            case .retargeted: jobs[0].target = .manager(sessionID: UUID())
            }
            hook.activityState = .done
        }
        f.scheduler.jobsProvider = { jobs }

        for task in f.scheduler.tick() { await task.value }

        #expect(f.recorder.sent.isEmpty)
        let run = try #require(f.recorder.runs.first)
        #expect(f.recorder.runs.count == 1)
        #expect(run.record.outcome == .skipped)
        let why = switch change {
        case .deleted: "The job was deleted"
        case .disabled: "The job was disabled"
        case .retargeted: "The job was retargeted to another Manager"
        }
        #expect(run.record.detail == "\(why) before its prompt went in; nothing was sent.")
        #expect(run.record.waitedSeconds == 30)
        #expect(!f.scheduler.managerJobs.isClaimed(f.manager.id))
    }

    /// The same for a later prompt: once the job is disabled, the rest of
    /// the run isn't typed in.
    @Test func aLaterPromptIsNotSentOnceTheJobIsDisabled() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let job = dueJob(.manager(sessionID: f.manager.id), prompts: ["first", "second"])
        var jobs = [job]
        f.recorder.afterSleep = { count in if count == 1 { jobs[0].enabled = false } }
        f.scheduler.jobsProvider = { jobs }

        for task in f.scheduler.tick() { await task.value }
        await settle { f.recorder.runs.count == 2 }

        #expect(f.recorder.sent.map(\.text) == ["first\n"])
        #expect(f.recorder.runs.map(\.record.outcome) == [.sent, .skipped])
        let stopped = try #require(f.recorder.runs.last)
        #expect(!stopped.advances)
        #expect(stopped.record.detail == "Prompt 2 of 2 was not sent, nor any after it (the ones before it were): The job was disabled.")
        #expect(!f.scheduler.managerJobs.isClaimed(f.manager.id))
    }

    /// Run now fires disabled jobs, so `enabled` doesn't stop a manual run.
    @Test func aManualRunOfADisabledJobStillSends() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var job = dueJob(.manager(sessionID: f.manager.id))
        job.enabled = false
        f.scheduler.jobsProvider = { [job] }

        _ = try await f.scheduler.runNowReporting(job.id)

        #expect(f.recorder.sent.count == 1)
        #expect(f.recorder.runs.first?.record.outcome == .sent)
    }

    // MARK: - The operator's draft

    /// A draft the operator hasn't sent holds the run, like a busy Manager:
    /// the paste would join it and Enter would submit both.
    @Test func aDraftInTheComposerHoldsTheRun() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.recorder.composer = .hasInput
        let job = dueJob(.manager(sessionID: f.manager.id), interval: 15)

        await tickAndWait(f, jobs: [job])

        #expect(f.recorder.sent.isEmpty)
        let run = try #require(f.recorder.runs.first)
        #expect(run.record.outcome == .skipped)
        #expect(run.record.detail == "The Manager was still holding an unsent draft in its composer after 15s; nothing was sent.")

        // A manual run errors at once with the same reason.
        f.scheduler.jobsProvider = { [job] }
        await #expect(throws: JobScheduler.RunNowError.managerNotReady("holding an unsent draft in its composer")) {
            _ = try await f.scheduler.runNowReporting(job.id)
        }
        #expect(f.recorder.sent.isEmpty)
    }

    /// The operator starts replying just as the turn the run waited out
    /// ends. The settle poll gives them time to start, the composer check
    /// sees the draft, and the run waits until the composer is empty again.
    @Test func anOperatorWhoStartsTypingAsATurnEndsIsNotTypedOver() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let hook = f.appState.hookState(for: f.manager.id)
        hook.activityState = .working
        f.recorder.afterSleep = { [recorder = f.recorder] count in
            if count == 1 { hook.activityState = .done }      // the turn ends
            if count == 2 { recorder.composer = .hasInput }   // during the settle poll
            if count == 4 { recorder.composer = .empty }      // the draft is gone
        }
        let job = dueJob(.manager(sessionID: f.manager.id))

        await tickAndWait(f, jobs: [job])

        #expect(f.recorder.sent.count == 1)
        #expect(f.recorder.composerAtSend == [.empty])
        // busy, settle, draft, draft, settle again, then sent.
        #expect(f.recorder.runs.first?.record.waitedSeconds == 75)
    }

    /// Only Claude Code's composer can be read; another agent's Manager is
    /// sent to on `agent_state` alone.
    @Test func aManagerRunningAnotherAgentIsNotHeldByTheComposerCheck() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.appState.sessions[0].agentKind = .codex
        f.recorder.composer = .notFound
        let job = dueJob(.manager(sessionID: f.manager.id))

        await tickAndWait(f, jobs: [job])

        #expect(f.recorder.sent.count == 1)
        #expect(f.recorder.runs.first?.record.outcome == .sent)
    }

    // MARK: - Later prompts that never go in

    /// The run already reads `sent`; a later prompt that can't be delivered
    /// adds a `failed` record saying which, without moving the schedule.
    @Test func aLaterPromptThatNeverGoesInIsRecorded() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        // The agent exits during the gap after the first prompt.
        f.recorder.afterSleep = { [recorder = f.recorder] count in
            if count == 1 { recorder.paneCommand = "zsh" }
        }
        let job = dueJob(.manager(sessionID: f.manager.id), prompts: ["first", "second", "third"])

        await tickAndWait(f, jobs: [job])
        await settle { f.recorder.runs.count == 2 }

        #expect(f.recorder.sent.map(\.text) == ["first\n"])
        #expect(f.recorder.runs.map(\.record.outcome) == [.sent, .failed])
        let failed = try #require(f.recorder.runs.last)
        #expect(failed.job == job.id)
        #expect(!failed.advances)
        #expect(!failed.record.manual)
        #expect(failed.record.sessionID == f.manager.id)
        #expect(failed.record.detail == "Prompt 2 of 3 was not sent, nor any after it (the ones before it were): "
            + "The Manager's agent isn't running (its pane is at a shell).")
        #expect(!f.scheduler.managerJobs.isClaimed(f.manager.id))
    }

    // MARK: - A fresh Manager per run

    /// Stands in for `createManagerSession`: adds a Manager, with its agent
    /// pane unless `paneUp` is false, and records each call.
    private func stubCreateManager(
        _ f: Fixture, paneUp: Bool = true
    ) -> () -> [(name: String, cwd: String, prompt: String, workspaceID: UUID, id: UUID)] {
        var created: [(name: String, cwd: String, prompt: String, workspaceID: UUID, id: UUID)] = []
        let appState = f.appState
        f.scheduler.managerJobs.createManager = { name, cwd, prompt, workspaceID, sessionID, _ in
            let session = Session(id: sessionID, name: name, status: .active, kind: .manager, agentKind: .claudeCode)
            appState.sessions.append(session)
            if paneUp {
                appState.terminals[session.id] = [
                    SessionTerminal(sessionID: session.id, cwd: cwd, command: "claude", isManaged: false),
                ]
            }
            created.append((name, cwd, prompt, workspaceID, session.id))
            return session.id
        }
        return { created }
    }

    @Test func aWorkspaceJobOpensAFreshManagerSeededWithTheFirstPrompt() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let workspace = WorkspaceInfo(name: "Corveil")
        try ConfigStore.saveConfig(AppConfig(workspaces: [workspace]), devRoot: f.root.path)
        let created = stubCreateManager(f)
        f.scheduler.managerJobs.briefWritten = { _ in true }
        let job = dueJob(.newManager, prompts: ["/flag-audit", "then publish"], workspace: "corveil")

        await tickAndWait(f, jobs: [job])
        await settle { f.recorder.sent.count == 1 }

        let made = try #require(created().first)
        #expect(created().count == 1)
        #expect(made.prompt == ManagerJobRunner.freshManagerPrompt("/flag-audit", jobName: job.name))
        #expect(made.workspaceID == workspace.id)
        // What the Manager actually receives: the workspace brief, then the
        // job's command behind an instruction to run it. A bare `/flag-audit`
        // there wouldn't be at the start of the message, so the harness
        // wouldn't expand it.
        let message = ManagerWorkspaceBrief.prompt(workspace: workspace, devRoot: f.root.path, followUp: made.prompt)
        #expect(!message.hasPrefix("/"))
        let tail = try #require(message.components(separatedBy: "\n---\n\n").last)
        #expect(tail == "Crow started this Manager for the scheduled job 'manager-job check'. "
            + "Run this skill command now, exactly as if the operator had typed it:\n\n/flag-audit\n")
        #expect(made.cwd == f.root.path)
        #expect(made.name.hasPrefix("manager-job check "))
        let run = try #require(f.recorder.runs.first)
        #expect(run.record.outcome == .sent)
        #expect(run.record.sessionID == made.id)
        // The first prompt rode the launch; only the second is typed.
        #expect(f.recorder.sent.map(\.text) == ["then publish\n"])
        #expect(f.appState.worktrees.isEmpty)
    }

    /// crow#1980: a run whose Manager is gone opens another in the job's
    /// workspace, and points every job aimed at the old one at it.
    @Test func aDeletedManagerIsReplacedInATerminalToo() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try ConfigStore.saveConfig(AppConfig(workspaces: [WorkspaceInfo(name: "Corveil")]), devRoot: f.root.path)
        let created = stubCreateManager(f)
        f.scheduler.managerJobs.briefWritten = { _ in true }
        let gone = UUID()
        var jobs = [
            dueJob(.manager(sessionID: gone), prompts: ["first", "second"], workspace: "Corveil", name: "brief"),
            dueJob(.manager(sessionID: gone), interval: 86400, workspace: "Corveil", name: "other"),
        ]
        f.scheduler.jobsProvider = { jobs }
        f.scheduler.onManagerReplaced = { gone, new, workspace in
            #expect(JobConfig.replaceManager(gone, with: new, workspace: workspace, in: &jobs))
        }

        for task in f.scheduler.tick() { await task.value }
        await settle { f.recorder.sent.count == 1 }

        let made = try #require(created().first)
        #expect(created().count == 1)
        // A Manager is already called "brief".
        #expect(made.name == "brief (2)")
        #expect(jobs.map(\.target) == [.manager(sessionID: made.id), .manager(sessionID: made.id)])
        let run = try #require(f.recorder.runs.first)
        #expect(run.record.outcome == .sent)
        #expect(run.record.detail?.contains("no longer exists") == true)
        #expect(f.recorder.sent.map(\.text) == ["second\n"], "the job's own move doesn't stop its run")
    }

    /// `create-manager` reports `seeded: false` when the brief file wasn't
    /// written or the pane never came up; the Manager then launched with no
    /// prompt. The run fails, names that Manager, and types nothing into it.
    @Test(arguments: [(briefWritten: false, paneUp: true), (briefWritten: true, paneUp: false)])
    func aFreshManagerThatLaunchedWithoutItsPromptFailsTheRun(briefWritten: Bool, paneUp: Bool) async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try ConfigStore.saveConfig(AppConfig(workspaces: [WorkspaceInfo(name: "Corveil")]), devRoot: f.root.path)
        let created = stubCreateManager(f, paneUp: paneUp)
        f.scheduler.managerJobs.briefWritten = { _ in briefWritten }
        let job = dueJob(.newManager, prompts: ["/flag-audit", "then publish"], workspace: "Corveil")

        await tickAndWait(f, jobs: [job])
        await settle { false }

        let made = try #require(created().first)
        let run = try #require(f.recorder.runs.first)
        #expect(f.recorder.runs.count == 1)
        #expect(run.record.outcome == .failed)
        #expect(run.record.sessionID == made.id)
        #expect(run.record.detail?.contains("launched without its first prompt") == true)
        #expect(run.advances)
        // No follow-up prompt is typed into an unseeded Manager.
        #expect(f.recorder.sent.isEmpty)
        #expect(!f.scheduler.managerJobs.isClaimed(made.id))
    }

    @Test func aWorkspaceJobForAMissingWorkspaceFails() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try ConfigStore.saveConfig(AppConfig(workspaces: [WorkspaceInfo(name: "Corveil")]), devRoot: f.root.path)
        var opened = 0
        f.scheduler.managerJobs.createManager = { _, _, _, _, id, _ in opened += 1; return id }

        await tickAndWait(f, jobs: [dueJob(.newManager, workspace: "Gone")])

        #expect(opened == 0)
        #expect(f.recorder.runs.first?.record.outcome == .failed)
    }

    /// The first prompt is the new Manager's launch argv, capped like
    /// `create-manager --prompt`.
    @Test func aWorkspaceJobWithAnOversizedFirstPromptFails() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try ConfigStore.saveConfig(AppConfig(workspaces: [WorkspaceInfo(name: "Corveil")]), devRoot: f.root.path)
        var opened = 0
        f.scheduler.managerJobs.createManager = { _, _, _, _, id, _ in opened += 1; return id }
        let huge = String(repeating: "x", count: ManagerCreation.maxPromptBytes + 1)

        await tickAndWait(f, jobs: [dueJob(.newManager, prompts: [huge], workspace: "Corveil")])

        #expect(opened == 0)
        #expect(f.recorder.runs.first?.record.outcome == .failed)
        #expect(f.recorder.runs.first?.record.detail?.contains("limit") == true)
    }

    // MARK: - Repo jobs are unchanged

    /// A repo job still goes through `runJob` (here it fails: no repo on
    /// disk), retries next tick, and never touches a Manager.
    @Test func aRepoJobNeverSendsToAManager() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let job = JobConfig(
            name: "nightly", workspace: "Corveil", repo: "corveil/not-cloned-here", prompts: [""],
            schedule: .interval(seconds: 300), createdAt: Date().addingTimeInterval(-600))

        await tickAndWait(f, jobs: [job])

        #expect(f.recorder.sent.isEmpty)
        let run = try #require(f.recorder.runs.first)
        #expect(run.record.outcome == .failed)
        #expect(!run.advances)
    }
}

/// The pure rules behind a Manager job run (CROW-1606).
@Suite("Manager job decisions")
struct ManagerJobDecisionTests {
    @Test func onlyAnIdleManagerIsSentTo() {
        #expect(ManagerJobRunner.dispatch(for: .idle) == .send)
        for busy in [AgentReadinessState.working, .waitingPermission, .starting, .usageLimited] {
            #expect(ManagerJobRunner.dispatch(for: busy) == .wait(busy))
        }
        guard case .unavailable = ManagerJobRunner.dispatch(for: .exited) else {
            Issue.record("an exited agent should fail the run"); return
        }
        guard case .unavailable = ManagerJobRunner.dispatch(for: nil) else {
            Issue.record("no agent terminal should fail the run"); return
        }
    }

    @Test func onlyAnEmptyComposerTakesAPaste() {
        #expect(ManagerJobRunner.composerHold(.empty) == nil)
        #expect(ManagerJobRunner.composerHold(nil) == nil)
        #expect(ManagerJobRunner.composerHold(.hasInput) == "holding an unsent draft in its composer")
        #expect(ManagerJobRunner.composerHold(.notFound) == "showing a screen other than its prompt box")
    }

    @Test func aFreshManagersSlashCommandIsWrappedSoItRunsBehindTheBrief() {
        let wrapped = ManagerJobRunner.freshManagerPrompt("  /crow-release-review corveil  ", jobName: "Releases")
        #expect(wrapped == "Crow started this Manager for the scheduled job 'Releases'. "
            + "Run this skill command now, exactly as if the operator had typed it:\n\n/crow-release-review corveil\n")
        #expect(ManagerJobRunner.freshManagerPrompt("/plugin:audit", jobName: "x").hasSuffix("\n\n/plugin:audit\n"))
        // Plain instructions, and paths, go as written.
        #expect(ManagerJobRunner.freshManagerPrompt("Summarize open PRs.", jobName: "x") == "Summarize open PRs.")
        #expect(ManagerJobRunner.freshManagerPrompt("/Users/me/brief.md", jobName: "x") == "/Users/me/brief.md")
        #expect(!ManagerJobRunner.isSlashCommand("/"))
        #expect(!ManagerJobRunner.isSlashCommand("/ spaced"))
        #expect(ManagerJobRunner.isSlashCommand("/flag-audit"))
    }

    @Test func aRunStopsOnceItsJobIsWithdrawn() {
        let job = JobConfig(
            name: "j", workspace: "", repo: "", prompts: ["/x"], schedule: .interval(seconds: 300),
            target: .manager(sessionID: UUID()))
        #expect(ManagerJobRunner.withdrawal(original: job, current: job, manual: false) == nil)
        #expect(ManagerJobRunner.withdrawal(original: job, current: nil, manual: true) == "The job was deleted")
        var retargeted = job
        retargeted.target = .newManager
        #expect(ManagerJobRunner.withdrawal(original: job, current: retargeted, manual: true)
            == "The job was retargeted to another Manager")
        var disabled = job
        disabled.enabled = false
        #expect(ManagerJobRunner.withdrawal(original: job, current: disabled, manual: false) == "The job was disabled")
        #expect(ManagerJobRunner.withdrawal(original: job, current: disabled, manual: true) == nil)
        // Editing the prompts or the schedule doesn't stop a run.
        var edited = job
        edited.prompts = ["/y"]
        edited.schedule = .interval(seconds: 60)
        #expect(ManagerJobRunner.withdrawal(original: job, current: edited, manual: false) == nil)
    }

    /// Auto-dispatch and Manager jobs share the run instruction; moving it
    /// into ``ManagerWorkspaceBrief/runSkillCommand(reason:command:thenWait:)``
    /// left auto-dispatch's text as it was.
    @Test func autoDispatchsFreshPromptIsUnchanged() {
        #expect(AutoDispatchController.freshPrompt(" /crow-workspace https://github.com/o/r/issues/3\n")
            == "Crow started this Manager for a `crow:auto` dispatch, because the primary Manager's context is large "
            + "and its prompt cache had expired. Run this skill command now, exactly as if the operator had typed it, "
            + "then wait:\n\n/crow-workspace https://github.com/o/r/issues/3\n")
    }

    @Test func theBusyWaitNeverRunsIntoTheNextRun() {
        #expect(ManagerJobRunner.busyWaitLimit(for: .interval(seconds: 300)) == 300)
        #expect(ManagerJobRunner.busyWaitLimit(for: .interval(seconds: 86_400)) == ManagerJobRunner.maxBusyWait)
        #expect(ManagerJobRunner.busyWaitLimit(for: .dailyAt(hour: 9, minute: 0, weekdays: [])) == ManagerJobRunner.maxBusyWait)
    }

    @Test func freshManagerNamesAreUnique() {
        let at = Date(timeIntervalSince1970: 1_765_206_000)  // 2025-12-08 15:00 UTC
        let utc = TimeZone(identifier: "UTC")!
        let base = ManagerJobRunner.managerName(jobName: "Flag audit", at: at, existing: [], timeZone: utc)
        #expect(base == "Flag audit 2025-12-08 15:00")
        #expect(ManagerJobRunner.managerName(jobName: "Flag audit", at: at, existing: [base], timeZone: utc)
            == "Flag audit 2025-12-08 15:00 (2)")
        let long = ManagerJobRunner.managerName(
            jobName: String(repeating: "x", count: 400), at: at, existing: [], timeZone: utc)
        #expect(Validation.isValidSessionName(long))
    }
}
