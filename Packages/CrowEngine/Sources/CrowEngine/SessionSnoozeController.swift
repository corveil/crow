import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

// Snoozing a session (crow#1828, the `threads.snooze` trial).
//
// `snooze-session` and `unsnooze-session` start and end a snooze here, the
// input router reports the operator's own messages, and a loop checks every
// snoozed session every 30 s against `SessionSnooze.wakeReason`, so a snooze
// ends on time with every browser closed. The rules are in CrowCore's
// `SessionSnooze`; this applies them and keeps the record in AppState and
// `store.json`.

/// Starts, ends and wakes snoozes. crowd has one, on `SessionService`. Writes
/// go to the shared, injected `JSONStore` (#728).
@MainActor
public final class SessionSnoozeController {
    /// Why a snooze verb did nothing. The message is the operator's.
    public enum SnoozeError: Error, LocalizedError, Equatable {
        /// The `threads.snooze` trial is off.
        case off
        case sessionNotFound
        /// ``SessionSnooze/refusal(_:pendingApproval:until:now:primaryManagerID:)`` said no.
        case refused(String)

        public var errorDescription: String? {
            switch self {
            case .off:
                "Snoozing is a trial behind the threads.snooze flag, which is off. Turn it on with: "
                    + "crow flag on threads.snooze"
            case .sessionNotFound:
                "Session not found"
            case .refused(let why):
                why
            }
        }
    }

    public let appState: AppState
    /// Nil keeps the record in memory only (tests).
    public let store: JSONStore?
    /// Whether the `threads.snooze` trial is on, read afresh at each use.
    /// Off until crowd wires it.
    public var isEnabled: () -> Bool
    /// Called after a snooze starts or ends, so open clients repaint now
    /// rather than at their next poll. crowd wires it to its `changed` push.
    public var onChange: (@MainActor () -> Void)?
    private let now: @Sendable () -> Date
    /// Each snoozed session's PR as the last check saw it: the PR rules wake
    /// on an edge from this. In memory, so after a crowd restart the first
    /// check only records it.
    private var prSeen: [UUID: SnoozePRSnapshot] = [:]
    private var loop: Task<Void, Never>?

    public init(
        appState: AppState, store: JSONStore?, isEnabled: @escaping () -> Bool = { false },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.appState = appState
        self.store = store
        self.isEnabled = isEnabled
        self.now = now
    }

    // MARK: - Snooze and unsnooze

    /// Snooze the session until `until` (``SessionSnooze/indefiniteUntil``
    /// for indefinitely), waking early also for the PR events in `wakeOn`.
    /// A time past ``SessionSnooze/indefiniteUntil`` (a huge `--for`) is
    /// indefinitely. Snoozing a snoozed session starts a new snooze from now.
    /// Returns the session as stored.
    @discardableResult
    public func snooze(sessionID: UUID, until: Date, wakeOn: [SnoozePRWake]) throws -> Session {
        guard isEnabled() else { throw SnoozeError.off }
        let until = min(until, SessionSnooze.indefiniteUntil)
        guard let session = session(sessionID) else { throw SnoozeError.sessionNotFound }
        let at = now()
        if let why = SessionSnooze.refusal(
            session, pendingApproval: Self.pendingApproval(session, appState: appState), until: until, now: at,
            primaryManagerID: AppState.managerSessionID) {
            throw SnoozeError.refused(why)
        }
        let events = SnoozePRWake.normalized(wakeOn)
        write(sessionID) { s in
            s.snoozedUntil = until
            s.snoozedAt = at
            s.snoozeWakeOn = events
        }
        // The PR as it is now: only what changes from here wakes it.
        prSeen[sessionID] = appState.prStatus[sessionID].map(SnoozePRSnapshot.init)
        var line = "[Snooze] session \(sessionID.uuidString) snoozed "
            + (SessionSnooze.isIndefinite(until) ? "indefinitely" : "until \(Self.iso(until))")
        if !events.isEmpty { line += " (wake on: \(events.map(\.rawValue).joined(separator: ", ")))" }
        // The trial's "noise" readout: snoozed again soon after a wake.
        if let woke = session.lastSnoozeWakeAt, at.timeIntervalSince(woke) < SessionSnooze.noiseWindow {
            line += "; snoozed again \(Int(at.timeIntervalSince(woke) / 60)) min after it woke (noise wake"
                + (session.lastSnoozeWakeReason.map { ": \($0.rawValue)" } ?? "") + ")"
        }
        CrowLog.info(line)
        onChange?()
        return self.session(sessionID) ?? session
    }

    /// End the session's snooze now, as the operator asked. Not a wake: no
    /// Woke pill, and ``Session/lastSnoozeWakeAt`` stays as it was. A
    /// session that isn't snoozed is left alone. Returns the session as
    /// stored, and whether it was snoozed.
    @discardableResult
    public func unsnooze(sessionID: UUID) throws -> (session: Session, wasSnoozed: Bool) {
        guard isEnabled() else { throw SnoozeError.off }
        guard let session = session(sessionID) else { throw SnoozeError.sessionNotFound }
        guard session.isSnoozed else { return (session, false) }
        end(sessionID) { _ in }
        CrowLog.info("[Snooze] session \(sessionID.uuidString) unsnoozed by the operator")
        onChange?()
        return (self.session(sessionID) ?? session, true)
    }

    // MARK: - Waking

    /// The operator sent the session a message (`crow send` from outside a
    /// Crow session, or the web composer): a snoozed session wakes. Called
    /// when they act: a direct send as it is delivered, a queued one as it
    /// is queued, never when the queue sends it later. Another session's
    /// send, an MCP client's and Crow's own prompts never call this.
    public func noteOperatorMessage(sessionID: UUID) {
        guard let session = session(sessionID), session.isSnoozed, isEnabled() else { return }
        wake(session, reason: .operatorMessage, at: now())
    }

    /// Check every snoozed session once, and wake each one whose time came
    /// or that something newer than its snooze needs. With the trial off,
    /// end every snooze left over, so nothing stays hidden behind a flag
    /// nobody can see.
    public func tick() {
        let snoozed = appState.sessions.filter(\.isSnoozed)
        guard !snoozed.isEmpty else {
            prSeen = [:]
            return
        }
        guard isEnabled() else {
            for session in snoozed {
                end(session.id) { _ in }
                CrowLog.info("[Snooze] session \(session.id.uuidString) unsnoozed: the threads.snooze trial is off")
            }
            prSeen = [:]
            onChange?()
            return
        }
        let at = now()
        var seen: [UUID: SnoozePRSnapshot] = [:]
        var finished = false
        for session in snoozed {
            // Completed or archived while snoozed: nothing is left to wait
            // for, so the snooze just ends.
            guard SessionSnooze.isOpen(session) else {
                end(session.id) { _ in }
                CrowLog.info("[Snooze] session \(session.id.uuidString) unsnoozed: the session is "
                    + session.status.rawValue)
                finished = true
                continue
            }
            let current = appState.prStatus[session.id].map(SnoozePRSnapshot.init)
            if let reason = SessionSnooze.wakeReason(
                session, request: Self.request(for: session, appState: appState),
                failedRunAt: Self.failedRunAt(for: session, appState: appState),
                previousPR: prSeen[session.id], currentPR: current, now: at) {
                wake(session, reason: reason, at: at)
            } else if let current {
                seen[session.id] = current
            }
        }
        prSeen = seen
        if finished { onChange?() }
    }

    /// Check now, then every ``SessionSnooze/checkInterval`` for the life of
    /// crowd.
    public func start() {
        loop?.cancel()
        tick()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(SessionSnooze.checkInterval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    // MARK: - Signals

    /// Whether the session's agent waits on an approval now: an SDK
    /// session's open request that isn't a question, or a terminal agent's
    /// permission prompt.
    public static func pendingApproval(_ session: Session, appState: AppState) -> Bool {
        guard let request = request(for: session, appState: appState) else { return false }
        return !request.isQuestion
    }

    /// The open request the session names first, and when it opened. An SDK
    /// session's from its runtime status (approvals ahead of questions,
    /// newer ahead of older); a terminal session's from its pending hook
    /// notification (`attention_since`), when that is a permission prompt or
    /// a question (`SnoozeRequestSignal(notificationType:since:)`).
    public static func request(for session: Session, appState: AppState) -> SnoozeRequestSignal? {
        if session.agentRuntime == .sdk {
            guard let request = AgentStateReport.publishedRuntimeStatus(for: session, appState: appState)?
                .pendingRequest, request.status == .pending,
                let since = RuntimeSessionStatus.parseTimestamp(request.createdAt) else { return nil }
            return SnoozeRequestSignal(isQuestion: request.kind == .userInput, since: since)
        }
        guard let notification = appState.existingHookState(for: session.id)?.pendingNotification else {
            return nil
        }
        return SnoozeRequestSignal(notificationType: notification.notificationType, since: notification.timestamp)
    }

    /// When an SDK session's latest run ended, if it failed. Terminal
    /// sessions report no failed runs.
    public static func failedRunAt(for session: Session, appState: AppState) -> Date? {
        guard session.agentRuntime == .sdk,
              let status = AgentStateReport.publishedRuntimeStatus(for: session, appState: appState),
              status.latestRunStatus == .failed else { return nil }
        return status.latestRunCompletedAt.flatMap(RuntimeSessionStatus.parseTimestamp)
    }

    // MARK: - Writes

    private func session(_ id: UUID) -> Session? {
        appState.sessions.first { $0.id == id }
    }

    /// End the snooze on its own: clear it and record the wake, then log
    /// one line naming the reason.
    private func wake(_ session: Session, reason: SnoozeWakeReason, at: Date) {
        end(session.id) { s in
            s.lastSnoozeWakeAt = at
            s.lastSnoozeWakeReason = reason
        }
        var line = "[Snooze] session \(session.id.uuidString) woke"
            + (reason == .timer ? "" : " early") + ": \(reason.rawValue) (\(reason.phrase))"
        if let since = session.snoozedAt {
            line += "; snoozed \(Int(at.timeIntervalSince(since) / 60)) min"
        }
        if let until = session.snoozedUntil {
            line += SessionSnooze.isIndefinite(until) ? ", indefinitely" : ", until \(Self.iso(until))"
        }
        CrowLog.info(line)
        onChange?()
    }

    /// Clear the snooze, plus whatever `also` records.
    private func end(_ id: UUID, also: (inout Session) -> Void) {
        prSeen[id] = nil
        write(id) { s in
            s.snoozedUntil = nil
            s.snoozedAt = nil
            s.snoozeWakeOn = []
            also(&s)
        }
    }

    /// Apply `change` to the session in AppState, then copy the snooze
    /// fields to the store. `updatedAt` stays: a snooze is not activity, and
    /// must not reset the retention clock.
    private func write(_ id: UUID, _ change: (inout Session) -> Void) {
        guard let index = appState.sessions.firstIndex(where: { $0.id == id }) else { return }
        change(&appState.sessions[index])
        let updated = appState.sessions[index]
        store?.mutate { data in
            guard let i = data.sessions.firstIndex(where: { $0.id == id }) else { return }
            data.sessions[i].snoozedUntil = updated.snoozedUntil
            data.sessions[i].snoozedAt = updated.snoozedAt
            data.sessions[i].snoozeWakeOn = updated.snoozeWakeOn
            data.sessions[i].lastSnoozeWakeAt = updated.lastSnoozeWakeAt
            data.sessions[i].lastSnoozeWakeReason = updated.lastSnoozeWakeReason
        }
    }

    nonisolated static func iso(_ date: Date) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt.string(from: date)
    }
}

/// A session's snooze on `get-session`, `list-sessions` and MCP
/// `list_sessions` rows (crow#1828). Every kind carries them.
public enum SessionSnoozeJSON {
    public static let fieldNames = [
        "snoozed_until", "snoozed_at", "snooze_wake_on", "last_snooze_wake_at", "last_snooze_wake_reason",
        "snooze_woke",
    ]

    public static func fields(for session: Session) -> [String: JSONValue] {
        let date: (Date?) -> JSONValue = { $0.map { .string(SessionSnoozeController.iso($0)) } ?? .null }
        return [
            "snoozed_until": date(session.snoozedUntil),
            "snoozed_at": date(session.snoozedAt),
            "snooze_wake_on": .array(session.snoozeWakeOn.map { .string($0.rawValue) }),
            "last_snooze_wake_at": date(session.lastSnoozeWakeAt),
            "last_snooze_wake_reason": session.lastSnoozeWakeReason.map { .string($0.rawValue) } ?? .null,
            // The sidebar's Woke pill: it woke after the operator last opened it.
            "snooze_woke": .bool(session.snoozeWokeUnseen),
        ]
    }
}
