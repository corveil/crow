import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// `start-agent` (crow#1622): start an SDK session's runner and give it the
/// first prompt. This is the SDK runtime's launch, as `setup.sh` typing
/// `claude --permission-mode plan …` into a managed terminal is the terminal
/// runtime's.
///
/// The runner itself (cwd, permission mode, resume by conversation id) is the
/// supervisor's (`AgentRuntimeControl.start`, crow#1618); this checks the
/// session first and bounds the whole call. The prompt is only ever sent to
/// the runner: never logged, never put in an error.
///
/// A launch can fail between its two steps: the runner is up (or comes up
/// after the deadline) without its first message. A retry then finishes that
/// launch instead of being refused as already running (`AgentLaunchLedger`).
/// While the first message's outcome is unknown (crowd's deadline, or the
/// runner didn't answer in time) the retry resends it under the same command
/// id to the same runner, which applies a command id once. That memory is the
/// runner process's own, so a runner that replaced it (one that exited, then
/// a start or restart recovery resuming the conversation) would apply it
/// again: the retry then sends nothing and says so. Once the runner has
/// refused the message, the retry uses a new id: the runner answers a
/// repeated id with its first answer, which would be that refusal again.
enum AgentRuntimeLaunch {
    /// The whole call's limit: the runner coming up, then the first message.
    static let limit: Duration = .seconds(60)

    /// The limit for `agent`. Grok Build's is longer (crow#2042): it can take
    /// over a minute to load a session, and the supervisor waits that out
    /// (`AgentRuntimeSupervisor.Timing.grokStart`). The clients wait longer
    /// still (`crow start-agent`, `crow send` and the web UI's table).
    ///
    /// Antigravity's is a little longer too (crow#2044): its runner first waits
    /// for an earlier `agy` of the session to end.
    static func limit(for agent: AgentKind) -> Duration {
        switch agent {
        case .grok: .seconds(160)
        case .antigravity: .seconds(75)
        default: limit
        }
    }

    /// The steps the call waits on, named in a timeout.
    enum Step: String, Sendable {
        case runnerReady = "the runner didn't report ready"
        case firstMessage = "the runner didn't accept the first message"
    }

    /// `attention` records the prompt as the session's kickoff (crow#1812)
    /// when it is the first message its agent gets. `attachments` go with the
    /// prompt, as the composer's do.
    static func start(
        sessionID: UUID, prompt: String?, attachments: [AgentRuntimeAttachment] = [], appState: AppState, runtime: any AgentRuntimeControl,
        limit: Duration? = nil, ledger: AgentLaunchLedger = .shared,
        attention: SessionAttentionRecorder? = nil
    ) async throws -> [String: JSONValue] {
        let (session, hasWorktree, live) = await MainActor.run {
            (appState.sessions.first { $0.id == sessionID }, appState.primaryWorktree(for: sessionID) != nil,
             Set(appState.sessions.map(\.id)))
        }
        await ledger.forget(except: live)
        guard let session else {
            throw DaemonRPCError.invalidParams("Unknown session_id (no such session)")
        }
        guard session.agentRuntime == .sdk else {
            throw DaemonRPCError.applicationError(
                "Session \(session.name) runs on the terminal runtime. start-agent starts SDK sessions only: "
                    + "create one with crow new-session --runtime sdk.")
        }
        guard hasWorktree else {
            throw DaemonRPCError.applicationError(
                "Session \(session.name) has no worktree to run in. Register one with crow add-worktree first.")
        }
        let unfinished = await ledger.unfinished(sessionID)
        let launch: AgentLaunchLedger.Launch
        switch await runtime.status(session: sessionID).state {
        case .starting, .running, .reconnecting, .replacing:
            // A runner a failed launch left without its first message: this
            // call finishes that launch. Any other running agent is refused.
            guard let unfinished else {
                throw DaemonRPCError.applicationError("Session \(session.name)'s agent is already running.")
            }
            launch = unfinished
        case .stopped, .stopping:
            // A runner still stopping is the supervisor's to wait out. An
            // unfinished launch carries on: its first message may be out.
            launch = if let unfinished { unfinished } else { await ledger.begin(sessionID) }
        }

        let limit = limit ?? Self.limit(for: session.agentKind)
        let deadline = ContinuousClock.now + limit
        let name = session.name
        let prompt = prompt.flatMap { $0.isEmpty ? nil : $0 }
        // Read before the send: the conversation id can arrive before it returns.
        let kickoff = prompt != nil
            ? await MainActor.run { attention?.awaitsKickoff(sessionID: sessionID) ?? false } : false
        do {
            // A conversation id on the session makes this a resume by id: the
            // runner continues that conversation rather than starting another.
            // A retry's start returns the runner already serving the session.
            // The ledger is updated inside each step, so a step that finishes
            // after the deadline still counts.
            let runner = try await withDeadline(deadline, step: .runnerReady, session: name, limit: limit) {
                let runner = try await runtime.start(session: sessionID)
                if prompt == nil { await ledger.finish(sessionID) }
                return runner
            }
            if let prompt {
                if launch.wentToAnotherRunner(than: runner.runnerID),
                   await conversationIsKnown(sessionID, appState: appState) {
                    // This runner continues the conversation the message may
                    // already be in, and doesn't know its id.
                    await ledger.finish(sessionID)
                    throw DaemonRPCError.applicationError(
                        "Session \(name)'s agent is running, but its first message wasn't sent again: the runner it "
                            + "went to stopped before confirming it, and this runner continues that conversation, "
                            + "so the message may already be in it. Check the conversation (crow get-session lists "
                            + "it under agent_conversations) before sending the prompt another way.")
                }
                let messageID = launch.messageID
                try await withDeadline(deadline, step: .firstMessage, session: name, limit: limit) {
                    await ledger.sending(sessionID, messageID: messageID, to: runner.runnerID)
                    do {
                        try await runtime.send(
                            session: sessionID, content: [.text(prompt)], attachments: attachments,
                            commandID: messageID, mode: .start)
                    } catch {
                        if !mayHaveLanded(error) { await ledger.refused(sessionID, messageID: messageID) }
                        throw error
                    }
                    await ledger.finish(sessionID)
                }
                if kickoff { await MainActor.run { attention?.markKickoff(sessionID: sessionID) } }
            }
        } catch let error as DaemonRPCError {
            throw error
        } catch {
            throw DaemonRPCError.applicationError(error.localizedDescription)
        }

        // Known now for a resumed conversation. A new one gets its id once
        // Claude Code reports it, shortly after the first message; `get-session`
        // shows it then.
        let conversation = await MainActor.run {
            appState.sessions.first { $0.id == sessionID }?.harnessConversationID
        }
        return [
            "session_id": .string(sessionID.uuidString),
            "agent_runtime": .string(AgentRuntime.sdk.rawValue),
            "conversation_id": conversation.flatMap { $0.isEmpty ? nil : .string($0) } ?? .null,
        ]
    }

    /// Whether a failed send may still reach the runner. `unavailable` is a
    /// timeout or a dropped connection: the runner may yet apply it, and
    /// resending under the same id is safe. The others are a refusal (the
    /// runner's, or the supervisor's before sending): it wasn't applied.
    static func mayHaveLanded(_ error: any Error) -> Bool {
        switch error as? AgentRuntimeError {
        case .runnerFailed, .refused, .notRunning: false
        case .unavailable, nil: true
        }
    }

    /// Whether the session has a conversation a start resumes: one a lost
    /// first message may be in. Without one, the runner holds a new
    /// conversation, which can't have it.
    private static func conversationIsKnown(_ sessionID: UUID, appState: AppState) async -> Bool {
        await MainActor.run {
            !(appState.sessions.first { $0.id == sessionID }?.harnessConversationID ?? "").isEmpty
        }
    }

    /// Run `op`, or fail at `deadline` naming `step`. Nothing waits for `op`
    /// past the deadline: the call returns the timeout then, and `op` (the
    /// supervisor's, which isn't cancellable) finishes on its own.
    static func withDeadline<T: Sendable>(
        _ deadline: ContinuousClock.Instant, step: Step, session: String, limit: Duration,
        _ op: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = FinishOnce()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let timer = Task {
                do {
                    try await Task.sleep(until: deadline, clock: .continuous)
                } catch {
                    return  // `op` finished first.
                }
                guard gate.claim() else { return }
                continuation.resume(throwing: DaemonRPCError.applicationError(
                    "Session \(session)'s SDK runtime didn't start in \(describe(limit)): \(step.rawValue)."))
            }
            Task {
                do {
                    let value = try await op()
                    if gate.claim() { continuation.resume(returning: value) }
                } catch {
                    if gate.claim() { continuation.resume(throwing: error) }
                }
                timer.cancel()
            }
        }
    }
}

extension AgentRuntimeLaunch {
    /// `60 s`, or `200 ms` under a second (tests).
    static func describe(_ limit: Duration) -> String {
        let (seconds, attoseconds) = limit.components
        return seconds >= 1 ? "\(seconds) s" : "\(attoseconds / 1_000_000_000_000_000) ms"
    }
}

/// The launches `start-agent` began and hasn't finished, by session: the
/// runner is up, or coming up, without its first message. In memory: after a
/// crowd restart a running runner counts as launched, so a retry is refused.
actor AgentLaunchLedger {
    static let shared = AgentLaunchLedger()

    struct Launch: Equatable, Sendable {
        /// The command id the first message goes out under.
        var messageID: UUID
        /// The message went out and its outcome is unknown.
        var sent = false
        /// The runner it went to, when that runner gave its id.
        var runnerID: String?

        /// Whether the message may be with a runner other than `runnerID`.
        /// Its memory of command ids is its own, so `runnerID` would apply
        /// the message again.
        func wentToAnotherRunner(than runnerID: String?) -> Bool {
            sent && (self.runnerID == nil || self.runnerID != runnerID)
        }
    }

    private var launches: [UUID: Launch] = [:]

    /// A new launch, with a new first-message id.
    func begin(_ session: UUID) -> Launch {
        let launch = Launch(messageID: UUID())
        launches[session] = launch
        return launch
    }

    /// The unfinished launch; nil once it has finished.
    func unfinished(_ session: UUID) -> Launch? { launches[session] }

    /// The message under `messageID` is going out to `runnerID`.
    func sending(_ session: UUID, messageID: UUID, to runnerID: String?) {
        guard launches[session]?.messageID == messageID else { return }
        launches[session]?.sent = true
        launches[session]?.runnerID = runnerID
    }

    /// The runner refused the message sent under `messageID`: it wasn't
    /// applied, and the retry sends it under a new id.
    func refused(_ session: UUID, messageID: UUID) {
        if launches[session]?.messageID == messageID { launches[session] = Launch(messageID: UUID()) }
    }

    func finish(_ session: UUID) { launches[session] = nil }

    /// Drop the launches of sessions that no longer exist.
    func forget(except live: Set<UUID>) { launches = launches.filter { live.contains($0.key) } }
}

/// `claim()` is true once: for the first of the work and the timer to finish.
/// `NSLock`, not `OSAllocatedUnfairLock`, which Linux doesn't have.
private final class FinishOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if finished { return false }
        finished = true
        return true
    }
}
