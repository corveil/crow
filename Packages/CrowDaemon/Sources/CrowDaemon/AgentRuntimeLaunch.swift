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
/// id, which the runner applies once. Once the runner has refused it, the
/// retry uses a new id: the runner answers a repeated id with its first
/// answer, which would be that refusal again.
enum AgentRuntimeLaunch {
    /// The whole call's limit: the runner coming up, then the first message.
    static let limit: Duration = .seconds(60)

    /// The steps the call waits on, named in a timeout.
    enum Step: String, Sendable {
        case runnerReady = "the runner didn't report ready"
        case firstMessage = "the runner didn't accept the first message"
    }

    static func start(
        sessionID: UUID, prompt: String?, appState: AppState, runtime: any AgentRuntimeControl,
        limit: Duration = Self.limit, ledger: AgentLaunchLedger = .shared
    ) async throws -> [String: JSONValue] {
        let (session, hasWorktree) = await MainActor.run {
            (appState.sessions.first { $0.id == sessionID }, appState.primaryWorktree(for: sessionID) != nil)
        }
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
        let messageID: UUID
        switch await runtime.status(session: sessionID).state {
        case .starting, .running, .reconnecting, .replacing:
            // A runner a failed launch left without its first message: this
            // call finishes that launch. Any other running agent is refused.
            guard let unfinished = await ledger.unfinished(sessionID) else {
                throw DaemonRPCError.applicationError("Session \(session.name)'s agent is already running.")
            }
            messageID = unfinished
        case .stopped, .stopping:
            // A runner still stopping is the supervisor's to wait out.
            messageID = await ledger.begin(sessionID)
        }

        let deadline = ContinuousClock.now + limit
        let name = session.name
        let prompt = prompt.flatMap { $0.isEmpty ? nil : $0 }
        do {
            // A conversation id on the session makes this a resume by id: the
            // runner continues that conversation rather than starting another.
            // A retry's start returns the runner already serving the session.
            // The ledger is updated inside each step, so a step that finishes
            // after the deadline still counts.
            try await withDeadline(deadline, step: .runnerReady, session: name, limit: limit) {
                _ = try await runtime.start(session: sessionID)
                if prompt == nil { await ledger.finish(sessionID) }
            }
            if let prompt {
                try await withDeadline(deadline, step: .firstMessage, session: name, limit: limit) {
                    do {
                        try await runtime.send(
                            session: sessionID, content: [.text(prompt)], commandID: messageID, mode: .start)
                    } catch {
                        if !mayHaveLanded(error) { await ledger.refused(sessionID, messageID: messageID) }
                        throw error
                    }
                    await ledger.finish(sessionID)
                }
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

    /// Run `op`, or fail at `deadline` naming `step`. Nothing waits for `op`
    /// past the deadline: the call returns the timeout then, and `op` (the
    /// supervisor's, which isn't cancellable) finishes on its own.
    static func withDeadline(
        _ deadline: ContinuousClock.Instant, step: Step, session: String, limit: Duration,
        _ op: @escaping @Sendable () async throws -> Void
    ) async throws {
        let gate = FinishOnce()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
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
                    try await op()
                    if gate.claim() { continuation.resume() }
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
/// runner is up, or coming up, without its first message. Each holds the
/// command id that message goes out under. In memory: after a crowd restart
/// a running runner counts as launched, so a retry is refused.
actor AgentLaunchLedger {
    static let shared = AgentLaunchLedger()

    private var launches: [UUID: UUID] = [:]

    /// A new launch, with a new first-message id.
    func begin(_ session: UUID) -> UUID {
        let id = UUID()
        launches[session] = id
        return id
    }

    /// The unfinished launch's first-message id; nil once it has finished.
    func unfinished(_ session: UUID) -> UUID? { launches[session] }

    /// The runner refused the message sent under `messageID`: the retry
    /// sends it under a new id.
    func refused(_ session: UUID, messageID: UUID) {
        if launches[session] == messageID { launches[session] = UUID() }
    }

    func finish(_ session: UUID) { launches[session] = nil }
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
