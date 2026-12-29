import CrowCore
import CrowPersistence
import Foundation

// Scheduled jobs on the SDK runtime (crow#1633).
//
// A terminal job types its prompts into tmux on a timer and guesses when the
// agent finished from hook state and a settle delay. An SDK job has turns with
// ids, so it does neither:
//
// - Each prompt is one turn. Prompt n+1 goes out through the session's input
//   route (#1623) only once turn n has completed.
// - Prompt n carries the command id `job:<session>:<n>` (n from 1). Its
//   message id is a UUID derived from that id, so the turn it opens has a
//   known id, and a resend is applied once by the runner. Once the runner has
//   taken it, a receipt under the command id records it in the event store
//   (#1619). After a crowd restart, delivery resumes at the first prompt with
//   neither a receipt nor a turn, and never sends one twice.
// - The run completes from the store: the last prompt's turn completed and
//   nothing is pending. A failed turn, or one the operator stopped, ends
//   delivery and leaves the session active, where its failure shows.
//
// The store is the only source of truth: a decision reads the turns and
// receipts it holds, never the runner's live board, so a restart can't tell
// a different story than the store does.

/// What became of the turn a job prompt opened, as delivery reads it.
public enum SDKJobTurnOutcome: Equatable, Sendable {
    /// Not in the store yet, or preparing, queued, starting, running, or
    /// waiting on an approval or a question. A turn a runner exit cut short
    /// reads this way until recovery (#1625) continues it or gives up.
    case inProgress
    case completed
    /// It failed, or a runner exit cut it short and recovery didn't continue it.
    case failed
    /// The operator stopped it, or it was withdrawn before it ran.
    case interrupted
}

/// What an SDK job run does now.
public enum SDKJobDecision: Equatable, Sendable {
    /// A turn is running or waiting on the operator, or the last prompt's
    /// turn hasn't shown up yet.
    case keepWaiting
    /// Send prompt `index` (from 0).
    case send(index: Int)
    /// The last prompt's turn completed with nothing pending: complete the session.
    case complete
    /// A turn failed or was stopped: send nothing more and leave the session
    /// active, where the failure shows.
    case stop
    /// The session is gone or no longer active, or the run outlived
    /// `maxWatchDuration`.
    case stopWatching
}

/// What became of one prompt's turn, and why it failed (crow#1980).
public struct SDKJobTurnResult: Equatable, Sendable {
    public var outcome: SDKJobTurnOutcome
    /// The failure's message, when it failed and the store has one.
    public var failure: String?
}

/// Drives scheduled job runs on the SDK runtime (crow#1633), one turn per
/// prompt. Owned by `JobScheduler`, which starts a run after `JobRunner`
/// created its session, adopts the runs a previous crowd left, and pokes it
/// on its tick. crowd also pokes it whenever the event store commits a
/// finished turn (`follow(_:runner:)`), so the next prompt goes out as soon as
/// the store has the last one's end.
@MainActor
public final class SDKJobRunner {
    // MARK: - Ids

    /// The command id of prompt `index` (from 0) of `session`'s run:
    /// `job:<session>:<n>`, with n counted from 1.
    public nonisolated static func commandID(session: UUID, index: Int) -> String {
        "job:\(session.uuidString.lowercased()):\(index + 1)"
    }

    /// The message id the runner gets for prompt `index`, derived from its
    /// command id the way recovery derives its own (#1625), so every resend
    /// carries the same id.
    public nonisolated static func messageUUID(session: UUID, index: Int) -> UUID {
        AgentRuntimeRecoveryPolicy.messageUUID(for: commandID(session: session, index: index))
    }

    /// The turn prompt `index` opens, as Claude Code's runner names it: from
    /// the message's id (`AgentRuntimeID.turn`), so it is known before the turn
    /// exists. Codex names its own turns, so read one with ``turn(_:in:)``.
    public nonisolated static func turnID(session: UUID, index: Int) -> String {
        AgentRuntimeID.turn(userMessageUUID: messageUUID(session: session, index: index).uuidString.lowercased())
    }

    /// The prompts a run sends: the job's non-empty prompts, trimmed, as the
    /// terminal run sends its follow-ups.
    public nonisolated static func prompts(of job: JobConfig) -> [String] {
        job.prompts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// The turn `expected` (``turnID(session:index:)``) names. Codex gives a
    /// turn its own id (`turn:codex:<native id>`), so there it is the turn whose
    /// opening user item ends in the message's id (crow#1980).
    nonisolated static func turn(
        _ expected: String, in turns: [String: AgentTurnProjection]
    ) -> AgentTurnProjection? {
        if let turn = turns[expected] { return turn }
        guard let message = expected.split(separator: ":").last else { return nil }
        return turns.values.first { $0.userItemID?.hasSuffix(":\(message)") == true }
    }

    // MARK: - Policy

    /// What became of `turnID`, read from the session's `turns`. A turn a
    /// runner exit cut short (`AgentRuntimeRecoveryPolicy.isCut`) reads as its
    /// continuation's outcome once recovery sent one, as failed once recovery
    /// posted its notice instead (`noticed`), and as in progress until then.
    public nonisolated static func outcome(
        ofTurn turnID: String, turns: [String: AgentTurnProjection], noticed: Set<String>
    ) -> SDKJobTurnOutcome {
        result(ofTurn: turnID, turns: turns, noticed: noticed).outcome
    }

    /// The same, with the failure's message.
    nonisolated static func result(
        ofTurn turnID: String, turns: [String: AgentTurnProjection], noticed: Set<String>
    ) -> SDKJobTurnResult {
        var id = turnID
        // Recovery chains at most `maxContinuations` continuations; the bound
        // only keeps a malformed store from looping.
        for _ in 0...(AgentRuntimeRecoveryPolicy.maxContinuations + 1) {
            guard let turn = Self.turn(id, in: turns) else { return .init(outcome: .inProgress) }
            switch turn.status {
            case .completed:
                return .init(outcome: .completed)
            case .interrupted, .cancelled:
                return .init(outcome: .interrupted)
            case .failed:
                let failed = SDKJobTurnResult(outcome: .failed, failure: turn.failure?.message)
                guard AgentRuntimeRecoveryPolicy.isCut(turn) else { return failed }
                let next = AgentRuntimeRecoveryPolicy.continuationTurnID(cutTurnID: turn.turnID)
                if Self.turn(next, in: turns) != nil {
                    id = next
                    continue
                }
                return noticed.contains(turn.turnID) ? failed : .init(outcome: .inProgress)
            default:
                return .init(outcome: .inProgress)
            }
        }
        return .init(outcome: .failed)
    }

    /// What to do with a run, from plain inputs, beside `JobScheduler`'s
    /// terminal `finishDecision`. `status == nil` means the session is gone.
    ///
    /// - Parameters:
    ///   - sent: how many prompts went out, in order: each has a receipt or a turn.
    ///   - lastTurn: the outcome of the turn of prompt `sent - 1`; ignored while
    ///     nothing was sent.
    ///   - turnActive: some turn of the session is running or waiting, the
    ///     operator's own included.
    ///   - requestPending: an approval or question is open.
    ///
    /// No settle delay: a turn id names the prompt it answers, so a turn of an
    /// earlier prompt is never taken for the last one's (CROW-561).
    public nonisolated static func sdkFinishDecision(
        now: Date,
        status: SessionStatus?,
        startedAt: Date,
        maxWatchDuration: TimeInterval,
        promptCount: Int,
        sent: Int,
        lastTurn: SDKJobTurnOutcome,
        turnActive: Bool,
        requestPending: Bool
    ) -> SDKJobDecision {
        guard let status, status == .active else { return .stopWatching }
        if now.timeIntervalSince(startedAt) >= maxWatchDuration { return .stopWatching }
        guard promptCount > 0 else { return .stopWatching }
        guard sent > 0 else { return .send(index: 0) }
        switch lastTurn {
        case .inProgress:
            return .keepWaiting
        case .failed, .interrupted:
            return .stop
        case .completed:
            // A pending approval or question pauses the run; it is never
            // answered for the operator. So does a turn the operator started.
            if requestPending || turnActive { return .keepWaiting }
            return sent < promptCount ? .send(index: sent) : .complete
        }
    }

    // MARK: - State

    /// One run being driven.
    struct Run: Equatable {
        let sessionID: UUID
        /// The prompts as the run started with them (`Session.jobPrompts`).
        let prompts: [String]
        /// When the run started: `maxWatchDuration` counts from here.
        let startedAt: Date
    }

    private let appState: AppState
    private let runtime: any AgentRuntimeControl
    private let store: AgentEventStore
    private let router: AgentInputRouter
    private let complete: @MainActor (UUID) -> Void
    private let now: () -> Date
    private let log: (String) -> Void
    let maxWatchDuration: TimeInterval
    /// A run this process drove is over (crow#1980): `(session, how it
    /// ended)`. The scheduler writes it into the job's run history.
    var onRunEnded: (UUID, JobRunEnd) -> Void = { _, _ in }

    private(set) var runs: [UUID: Run] = [:]
    /// Runs this process stopped (failed, stopped by the operator, timed
    /// out): never adopted again, so a tick doesn't re-read them forever.
    private var settled: Set<UUID> = []
    private var advancing: Set<UUID> = []
    private var again: Set<UUID> = []
    /// Turns the store reads per decision: a job's own turns, any of the
    /// operator's, and recovery's continuations fit well inside it.
    nonisolated static let turnWindow = 50

    /// Set once crowd has reattached the runners a previous crowd left and
    /// recovery has run. Until then nothing is sent: a runner that reads as
    /// stopped may only not be reattached yet, and starting another would put
    /// two runners on one conversation.
    public private(set) var ready: Bool

    public init(
        appState: AppState,
        runtime: any AgentRuntimeControl,
        store: AgentEventStore,
        router: AgentInputRouter? = nil,
        complete: @escaping @MainActor (UUID) -> Void,
        ready: Bool = false,
        maxWatchDuration: TimeInterval = 12 * 3600,
        now: @escaping () -> Date = { Date() },
        log: @escaping (String) -> Void = { CrowLog.info("[SDKJobRunner] \($0)") }
    ) {
        self.appState = appState
        self.runtime = runtime
        self.store = store
        self.router = router ?? AgentInputRouter(appState: appState, runtime: runtime)
        self.complete = complete
        self.ready = ready
        self.maxWatchDuration = maxWatchDuration
        self.now = now
        self.log = log
    }

    /// Whether this runner drives `sessionID`'s run now.
    public func isWatching(_ sessionID: UUID) -> Bool { runs[sessionID] != nil }

    // MARK: - Starting and adopting runs

    /// Start driving the run `JobRunner` just created: sends the first prompt
    /// now when crowd is ready, else once it is.
    public func begin(sessionID: UUID) async {
        guard adopt(sessionID, startedAt: now()) else { return }
        await advance(sessionID)
    }

    /// Adopt an SDK job session a previous crowd was driving, from its stored
    /// prompts. Its watch counts from the session's creation, so a run older
    /// than `maxWatchDuration` isn't resumed, unless the operator had it set
    /// aside and let it go since then. Returns whether it is driven now.
    @discardableResult
    public func adopt(_ sessionID: UUID, startedAt: Date? = nil) -> Bool {
        guard runs[sessionID] == nil, !settled.contains(sessionID),
              let session = appState.sessions.first(where: { $0.id == sessionID }),
              Self.shouldAdopt(session), let prompts = session.jobPrompts else { return false }
        runs[sessionID] = Run(sessionID: sessionID, prompts: prompts, startedAt: startedAt ?? session.createdAt)
        return true
    }

    /// An active SDK job session with its prompts: one this runner drives.
    public nonisolated static func shouldAdopt(_ session: Session) -> Bool {
        session.kind == .job && session.status == .active && session.agentRuntime == .sdk
            && !(session.jobPrompts ?? []).isEmpty
    }

    /// crowd is ready to start runners and send: drive every run now.
    @discardableResult
    public func markReady() -> [Task<Void, Never>] {
        ready = true
        return advanceAll()
    }

    /// A turn of `sessionID` ended in the store, or something else changed:
    /// look at its run again.
    public func poke(_ sessionID: UUID) {
        guard runs[sessionID] != nil else { return }
        Task { await self.advance(sessionID) }
    }

    /// Look at every run once: the scheduler's tick.
    @discardableResult
    public func advanceAll() -> [Task<Void, Never>] {
        runs.keys.map { id in Task { await self.advance(id) } }
    }

    // MARK: - Advancing

    /// Decide `sessionID`'s run and act on it. One pass at a time per run; a
    /// poke during a pass runs one more pass after it.
    public func advance(_ sessionID: UUID) async {
        if advancing.contains(sessionID) {
            again.insert(sessionID)
            return
        }
        advancing.insert(sessionID)
        defer { advancing.remove(sessionID) }
        repeat {
            again.remove(sessionID)
            do {
                try await advanceOnce(sessionID)
            } catch {
                log("job run \(sessionID.uuidString): reading its turns failed (\(error.localizedDescription)); "
                    + "trying again on the next tick")
            }
        } while again.contains(sessionID)
    }

    private func advanceOnce(_ id: UUID) async throws {
        guard let run = runs[id] else { return }
        let session = appState.sessions.first { $0.id == id }
        // Back on the terminal (the crash-loop fallback, or the flag turned
        // off): that runtime has no turns to read, so delivery ends here.
        if let session, session.agentRuntime != .sdk {
            log("job run \(id.uuidString) left the SDK runtime; its remaining prompts aren't sent")
            settle(id)
            onRunEnded(id, JobRunEnd(at: now(), detail: "Its session left the SDK runtime before the run ended."))
            return
        }
        // The crash limit stopped its runner and it stayed on the SDK runtime
        // (an OpenCode job, crow#2039). Sending the next prompt would start it
        // again on every pass, so the run ends here; the operator's message
        // still brings the session back.
        if session?.isAgentCrashStopped == true {
            log("job run \(id.uuidString): its runner kept failing, so Crow stopped it; sending nothing more")
            settle(id)
            onRunEnded(id, JobRunEnd(
                at: now(), failed: true, detail: "Its SDK runner kept failing, so Crow stopped it before the run ended."))
            return
        }
        // Set aside with no end time: the run waits, whatever its turns did,
        // and picks up on the first pass after that (crow#1987).
        if session?.isHeld == true { return }
        let view = try await store.recoveryView(session: id, turnLimit: Self.turnWindow)
        let turns = Dictionary(view.recentTurns.map { ($0.turnID, $0) }, uniquingKeysWith: { first, _ in first })
        var sent = 0
        while sent < run.prompts.count {
            if Self.turn(Self.turnID(session: id, index: sent), in: turns) != nil {
                sent += 1
                continue
            }
            guard let receipt = try await store.receipt(commandID: Self.commandID(session: id, index: sent)),
                  receipt.status == .accepted else { break }
            sent += 1
        }
        var last = SDKJobTurnResult(outcome: .inProgress)
        if sent > 0 {
            last = Self.result(
                ofTurn: Self.turnID(session: id, index: sent - 1), turns: turns,
                noticed: try await noticedCutTurns(view.recentTurns))
        }
        let lastTurn = last.outcome
        let decision = Self.sdkFinishDecision(
            now: now(), status: session?.status, startedAt: max(run.startedAt, session?.snoozeHoldEndedAt ?? .distantPast),
            maxWatchDuration: maxWatchDuration,
            promptCount: run.prompts.count, sent: sent, lastTurn: lastTurn,
            turnActive: view.status?.activeTurnID != nil, requestPending: !view.pendingRequests.isEmpty)
        switch decision {
        case .keepWaiting:
            return
        case .send(let index):
            await send(run, index: index)
        case .complete:
            log("job run \(id.uuidString): all \(run.prompts.count) prompt(s) done; completing the session")
            runs[id] = nil
            complete(id)
            onRunEnded(id, JobRunEnd(at: now()))
        case .stop:
            log("job run \(id.uuidString): prompt \(sent) of \(run.prompts.count)'s turn "
                + "\(lastTurn == .interrupted ? "was stopped" : "failed"); sending nothing more")
            settle(id)
            onRunEnded(id, Self.end(
                ofPrompt: sent, of: run.prompts.count, stopped: lastTurn == .interrupted, failure: last.failure, at: now()))
        case .stopWatching:
            settle(id)
            // Still active: it ran out of time. Otherwise the operator
            // deleted or completed it, which says nothing about the job.
            let timedOut = session?.status == .active
            onRunEnded(id, JobRunEnd(
                at: now(), failed: timedOut,
                detail: timedOut ? "The run hadn't finished after \(Int(maxWatchDuration / 3600))h." : nil))
        }
    }

    /// How a run ends when prompt `number` (from 1) of `total`'s turn failed,
    /// or was `stopped` by the operator, which is not a failure.
    nonisolated static func end(
        ofPrompt number: Int, of total: Int, stopped: Bool, failure: String?, at: Date
    ) -> JobRunEnd {
        var detail = "Prompt \(number) of \(total)'s turn " + (stopped ? "was stopped" : "failed")
        if !stopped, let failure, !failure.isEmpty { detail += ": \(failure)" }
        if number < total { detail += (detail.hasSuffix(".") ? "" : ".") + " The prompts after it weren't sent." }
        return JobRunEnd(at: at, failed: !stopped, detail: detail)
    }

    // MARK: - Reading the store for a Manager run (crow#1980)

    /// Whether the prompt sent under `commandID`, which opens `turnID`, already
    /// reached `session`'s agent: the store has its turn or its receipt.
    func isTaken(session: UUID, commandID: String, turnID: String) async throws -> Bool {
        if try await store.receipt(commandID: commandID)?.status == .accepted { return true }
        return Self.turn(turnID, in: try await self.turns(session: session)) != nil
    }

    /// Record that `session`'s runner took the prompt sent under `commandID`.
    func recordTaken(session: UUID, commandID: String) async throws {
        try await store.append(
            session: session, events: [], command: AgentCommand(id: commandID, type: "job_prompt", sessionID: session))
    }

    /// What became of `turnID` in `session`.
    func result(session: UUID, turnID: String) async throws -> SDKJobTurnResult {
        let turns = try await self.turns(session: session)
        return Self.result(
            ofTurn: turnID, turns: turns, noticed: try await noticedCutTurns(Array(turns.values)))
    }

    private func turns(session: UUID) async throws -> [String: AgentTurnProjection] {
        let recent = try await store.recoveryView(session: session, turnLimit: Self.turnWindow).recentTurns
        return Dictionary(recent.map { ($0.turnID, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The cut turns recovery posted its notice for instead of continuing them.
    private func noticedCutTurns(_ turns: [AgentTurnProjection]) async throws -> Set<String> {
        var noticed: Set<String> = []
        for turn in turns where AgentRuntimeRecoveryPolicy.isCut(turn) {
            let commandID = AgentRuntimeRecoveryPolicy.noticeCommandID(cutTurnID: turn.turnID)
            if try await store.receipt(commandID: commandID) != nil { noticed.insert(turn.turnID) }
        }
        return noticed
    }

    private func settle(_ id: UUID) {
        runs[id] = nil
        settled.insert(id)
    }

    /// Send prompt `index`, starting the runner when none runs, then record
    /// its receipt. Anything in the way (crowd not ready, a runner still
    /// connecting, a refusal) leaves it for the next pass under the same id.
    private func send(_ run: Run, index: Int) async {
        let id = run.sessionID
        guard ready else { return }
        let info = await runtime.status(session: id)
        switch info.state {
        case .stopped:
            // The first prompt's runner, or one that went away between turns
            // (a reboot). Resumes the session's conversation by id.
            do {
                _ = try await runtime.start(session: id)
            } catch {
                log("job run \(id.uuidString): the runner didn't start (\(error.localizedDescription)); "
                    + "prompt \(index + 1) waits")
                return
            }
        case .running where info.connected:
            break
        default:
            return
        }
        let commandID = Self.commandID(session: id, index: index)
        do {
            // Queued: it never joins a turn the operator started.
            try await router.deliver(
                sessionID: id, text: run.prompts[index], mode: .queue, origin: .scheduledJob,
                commandID: Self.messageUUID(session: id, index: index))
        } catch {
            log("job run \(id.uuidString): prompt \(index + 1) wasn't sent (\(error.localizedDescription)); "
                + "trying again")
            return
        }
        do {
            try await store.append(
                session: id, events: [], command: AgentCommand(id: commandID, type: "job_prompt", sessionID: id))
        } catch {
            // Its turn records it too, once the runner reports it.
            log("job run \(id.uuidString): prompt \(index + 1)'s receipt wasn't stored (\(error.localizedDescription))")
        }
        log("job run \(id.uuidString): sent prompt \(index + 1) of \(run.prompts.count) (\(commandID))")
    }

    // MARK: - Following the store

    /// Pokes `runner` for every committed batch that ends a turn of a session
    /// it drives, so the next prompt goes out once the store has the turn's
    /// end. Returns when the store closes.
    public nonisolated static func follow(_ store: AgentEventStore, runner: SDKJobRunner) async {
        for await batch in await store.committedBatches() {
            let endsTurn = batch.events.contains {
                if case .turnCompleted = $0.event.body { return true }
                return false
            }
            guard endsTurn else { continue }
            await runner.poke(batch.sessionID)
        }
    }
}
