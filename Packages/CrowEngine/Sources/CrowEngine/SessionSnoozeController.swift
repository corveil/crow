import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

// Snoozing a session (crow#1828).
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
        case sessionNotFound
        /// ``SessionSnooze/refusal(_:pendingApproval:until:now:primaryManagerID:)`` said no.
        case refused(String)

        public var errorDescription: String? {
            switch self {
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
    /// Called after a snooze starts or ends, so open clients repaint now
    /// rather than at their next poll. crowd wires it to its `changed` push.
    public var onChange: (@MainActor () -> Void)?
    /// The config the needs are worked out against and the idle move's
    /// setting is read from. Read on every check. Nil moves nothing by itself.
    public var config: (@MainActor () -> AppConfig?)?
    /// Every pane's command, from one tmux read a check: the read
    /// `list-sessions` rows use, so a row and its snooze agree on whether a
    /// terminal agent has exited. The agent exit monitor's marks alone miss an
    /// extra Manager's. Unset (tests), only the marks count.
    public var paneCommands: (@MainActor () -> [UUID: String]?)?
    private let now: @Sendable () -> Date
    /// The needs Crow can't rule out yet for a session, and why
    /// (`IssueTracker.unsettledNeeds(for:)`): its PR verdicts are in memory,
    /// so after a restart it has to work each one out again.
    public var unsettledNeeds: (@MainActor (Session) -> [SessionNeedKind: NeedUnsettled])?
    /// When ``start()`` ran: see ``SessionSnooze/needsSettle``.
    private var startedAt: Date?
    /// Each snoozed session's PR as the last check saw it: the PR rules wake
    /// on an edge from this. In memory, so after a crowd restart the first
    /// check only records it.
    private var prSeen: [UUID: SnoozePRSnapshot] = [:]
    /// Snoozed sessions whose pane the last check found at a shell, with no
    /// mark from the exit monitor. One read can catch an agent between two
    /// processes, so the second in a row wakes the session.
    private var shellSeen: Set<UUID> = []
    private var loop: Task<Void, Never>?

    public init(
        appState: AppState, store: JSONStore?,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.appState = appState
        self.store = store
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
        let until = min(until, SessionSnooze.indefiniteUntil)
        guard let session = session(sessionID) else { throw SnoozeError.sessionNotFound }
        let at = now()
        if let why = SessionSnooze.refusal(
            session, pendingApproval: Self.pendingApproval(session, appState: appState), until: until, now: at,
            primaryManagerID: AppState.managerSessionID) {
            throw SnoozeError.refused(why)
        }
        let events = SnoozePRWake.normalized(wakeOn)
        begin(session, until: until, wakeOn: events, at: at, idle: false, panes: readPanes())
        var line = "[Snooze] session \(sessionID.uuidString) snoozed "
            + (SessionSnooze.isIndefinite(until) ? "indefinitely" : "until \(Self.iso(until))")
        if !events.isEmpty { line += " (wake on: \(events.map(\.rawValue).joined(separator: ", ")))" }
        // Snoozed again soon after a wake: the wake was noise.
        if let woke = session.lastSnoozeWakeAt, at.timeIntervalSince(woke) < SessionSnooze.noiseWindow {
            line += "; snoozed again \(Int(at.timeIntervalSince(woke) / 60)) min after it woke (noise wake"
                + (session.lastSnoozeWakeReason.map { ": \($0.rawValue)" } ?? "") + ")"
        }
        CrowLog.info(line)
        onChange?()
        return self.session(sessionID) ?? session
    }

    /// Record the snooze, and what is there as it starts: only what changes
    /// from here wakes it.
    private func begin(
        _ session: Session, until: Date, wakeOn: [SnoozePRWake], at: Date, idle: Bool, panes: PaneRead
    ) {
        // Too soon after crowd started to know what is there: the first check
        // after ``SessionSnooze/needsSettle`` records it. So does the first
        // that can read the session's pane, when this one couldn't. A PR Crow
        // hasn't read since it started may already be stuck. One it is still
        // trying to rebase or merge isn't, and giving up on it is news.
        let unread = (unsettledNeeds?(session) ?? [:]).filter { $0.value == .unread }
        let known = settling(at) || panes.failed(for: session) ? nil : SessionSnooze.newNeed(
            known: nil, needs: SessionNeeds.needs(
                for: session, appState: appState, config: config?(), paneCommands: panes.commands, now: at),
            unsettled: Set(unread.keys)).known
        shellSeen.remove(session.id)
        write(session.id) { s in
            s.snoozedUntil = until
            s.snoozedAt = at
            s.snoozeWakeOn = wakeOn
            s.snoozeKnownNeeds = known
            s.snoozedForIdle = idle
        }
        prSeen[session.id] = appState.prStatus[session.id].map(SnoozePRSnapshot.init)
    }

    /// Set the session aside with no end time, waking on every PR event: what
    /// `set-status paused`, an older Crow's word for it, does (crow#1987).
    @discardableResult
    public func pause(sessionID: UUID) throws -> Session {
        try snooze(sessionID: sessionID, until: SessionSnooze.indefiniteUntil, wakeOn: SnoozePRWake.allCases)
    }

    /// End the session's snooze now, as the operator asked. Not a wake: no
    /// Woke pill, and ``Session/lastSnoozeWakeAt`` stays as it was. A
    /// session that isn't snoozed is left alone. Returns the session as
    /// stored, and whether it was snoozed.
    @discardableResult
    public func unsnooze(sessionID: UUID) throws -> (session: Session, wasSnoozed: Bool) {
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
        guard let session = session(sessionID), session.isSnoozed else { return }
        wake(session, reason: .operatorMessage, at: now())
    }

    /// Check every snoozed session once, and wake each one whose time came
    /// or that something newer than its snooze needs. Then move the sessions
    /// that have been idle for a week to Later (crow#1987).
    public func tick() {
        let at = now()
        let config = self.config?()
        let panes = readPanes()
        var changed = false
        var seen: [UUID: SnoozePRSnapshot] = [:]
        for session in appState.sessions where session.isSnoozed {
            // Completed or archived while snoozed: nothing is left to wait
            // for, so the snooze just ends.
            guard SessionSnooze.isOpen(session) else {
                end(session.id) { _ in }
                CrowLog.info("[Snooze] session \(session.id.uuidString) unsnoozed: the session is "
                    + session.status.rawValue)
                changed = true
                continue
            }
            let current = appState.prStatus[session.id].map(SnoozePRSnapshot.init)
            var reason = SessionSnooze.wakeReason(
                session, request: Self.request(for: session, appState: appState),
                failedRunAt: Self.failedRunAt(for: session, appState: appState),
                previousPR: prSeen[session.id], currentPR: current, now: at)
            if reason == nil || reason == .timer, !settling(at) {
                let compared = compareNeeds(session, config: config, panes: panes, at: at)
                reason = compared.wake ?? reason
                if reason == nil, compared.known != session.snoozeKnownNeeds {
                    write(session.id) { $0.snoozeKnownNeeds = compared.known }
                }
            }
            if let reason {
                wake(session, reason: reason, at: at)
            } else if session.snoozedForIdle, workedSinceSnooze(session) {
                // Crow set it aside for being idle, and it isn't any more. No
                // wake: nothing needs the operator.
                end(session.id) { _ in }
                CrowLog.info("[Snooze] session \(session.id.uuidString) unsnoozed: its agent worked again")
                changed = true
            } else if let current {
                seen[session.id] = current
            }
        }
        prSeen = seen
        if setAsideIdle(at: at, config: config, panes: panes) { changed = true }
        if changed { onChange?() }
    }

    /// Whether the session's agent works now, or ran a turn since the snooze
    /// began, which can start and end between two checks.
    private func workedSinceSnooze(_ session: Session) -> Bool {
        if SessionNeeds.isWorking(session, appState: appState) { return true }
        guard let since = session.snoozedAt,
              let turn = SessionInboxTime.lastTurnAt(for: session, appState: appState) else { return false }
        return turn > since
    }

    /// One tmux read, and whether tmux was asked and couldn't answer.
    private struct PaneRead {
        var commands: [UUID: String]?
        var asked: Bool
        /// Nobody can tell whether this session's agent has exited.
        func failed(for session: Session) -> Bool {
            asked && commands == nil && session.agentRuntime != .sdk
        }
    }

    private func readPanes() -> PaneRead {
        PaneRead(commands: paneCommands?(), asked: paneCommands != nil)
    }

    /// ``SessionSnooze/newNeed(known:needs:unsettled:)`` for a snoozed session,
    /// except that an exit only the pane shows waits for a second check, and a
    /// read that failed neither forgets an exit that was known nor starts the
    /// record.
    private func compareNeeds(
        _ session: Session, config: AppConfig?, panes: PaneRead, at: Date
    ) -> (wake: SnoozeWakeReason?, known: [SessionNeedKind: [String]]?) {
        var needs = SessionNeeds.needs(
            for: session, appState: appState, config: config, paneCommands: panes.commands, now: at)
        let known = session.snoozeKnownNeeds
        if panes.failed(for: session) {
            guard let known else { return (nil, nil) }
            if known[.agentExited] != nil, !needs.contains(where: { $0.kind == .agentExited }) {
                needs.append(SessionNeed(.agentExited, message: ""))
            }
        } else if session.agentRuntime != .sdk, let known, known[.agentExited] == nil,
                  let exit = needs.firstIndex(where: { $0.kind == .agentExited }), needs[exit].since == nil {
            // `since` is the monitor's mark: without one, only the pane says so.
            if shellSeen.insert(session.id).inserted { needs.remove(at: exit) }
        } else {
            shellSeen.remove(session.id)
        }
        var unsettled = Set((unsettledNeeds?(session) ?? [:]).keys)
        if known?[.agentExited] != nil, !agentSeen(session, panes: panes, at: at) {
            unsettled.insert(.agentExited)
        }
        let compared = SessionSnooze.newNeed(known: known, needs: needs, unsettled: unsettled)
        return (compared.wake, compared.known)
    }

    /// Whether the session's agent is up. One that exited hasn't come back
    /// while it only reads as starting, or while its pane isn't there yet
    /// after a reboot.
    private func agentSeen(_ session: Session, panes: PaneRead, at: Date) -> Bool {
        if session.agentRuntime != .sdk, let commands = panes.commands,
           let pane = AgentStateReport.agentTerminal(for: session, appState: appState), commands[pane.id] == nil {
            return false
        }
        switch SessionNeeds.agentState(for: session, appState: appState, paneCommands: panes.commands, now: at) {
        case nil, .starting?, .exited?: return false
        case .idle?, .working?, .waitingPermission?, .usageLimited?: return true
        }
    }

    /// Snooze every session that has been idle for a week, with no end time,
    /// until something needs the operator or its agent works again. One whose
    /// PR Crow may be about to give up on isn't idle. Returns whether any was.
    private func setAsideIdle(at: Date, config: AppConfig?, panes: PaneRead) -> Bool {
        let visitsSince = terminalVisitsSince(at)
        guard let config, config.sidebar.moveIdleToLater, !settling(at) else { return false }
        var moved = false
        for session in appState.sessions where !panes.failed(for: session) {
            let needs = SessionNeeds.needs(
                for: session, appState: appState, config: config, paneCommands: panes.commands, now: at)
            guard SessionNeeds.idleForAWeek(
                session, needs: needs, appState: appState, terminalVisitsSince: visitsSince, now: at)
            else { continue }
            if unsettledNeeds?(session).values.contains(.trying) == true { continue }
            begin(session, until: SessionSnooze.indefiniteUntil, wakeOn: SnoozePRWake.allCases, at: at, idle: true,
                  panes: panes)
            CrowLog.info("[Snooze] session \(session.id.uuidString) moved to Later: idle for a week")
            moved = true
        }
        return moved
    }

    /// ``StoreData/terminalVisitsSince``, recorded by the first check that
    /// finds none. Nil without a store.
    private func terminalVisitsSince(_ at: Date) -> Date? {
        guard let store else { return nil }
        if let since = store.data.terminalVisitsSince { return since }
        store.mutate { $0.terminalVisitsSince = at }
        return at
    }

    /// Whether crowd started too recently to compare anything with what a
    /// snooze began with (``SessionSnooze/needsSettle``).
    private func settling(_ at: Date) -> Bool {
        startedAt.map { at.timeIntervalSince($0) < SessionSnooze.needsSettle } ?? false
    }

    /// Check now, then every ``SessionSnooze/checkInterval`` for the life of
    /// crowd.
    public func start() {
        loop?.cancel()
        startedAt = now()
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

    /// When the session's last run or turn ended, if it failed.
    public static func failedRunAt(for session: Session, appState: AppState) -> Date? {
        guard session.agentRuntime == .sdk else {
            return SessionNeeds.runFailed(session, appState: appState)?.since
        }
        guard let status = AgentStateReport.publishedRuntimeStatus(for: session, appState: appState),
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
        shellSeen.remove(id)
        let ended = now()
        write(id) { s in
            s.snoozedUntil = nil
            s.snoozedAt = nil
            s.snoozeWakeOn = []
            s.snoozeKnownNeeds = nil
            s.snoozedForIdle = false
            s.snoozeEndedAt = ended
            also(&s)
        }
    }

    /// Apply `change` to the session in AppState, then copy the snooze
    /// fields to the store. `updatedAt` stays: a snooze is not activity, and
    /// must not reset the retention clock.
    private func write(_ id: UUID, _ change: (inout Session) -> Void) {
        guard let index = appState.sessions.firstIndex(where: { $0.id == id }) else { return }
        let wasHeld = appState.sessions[index].isHeld
        change(&appState.sessions[index])
        if wasHeld, !appState.sessions[index].isHeld { appState.sessions[index].snoozeHoldEndedAt = now() }
        let updated = appState.sessions[index]
        store?.mutate { data in
            guard let i = data.sessions.firstIndex(where: { $0.id == id }) else { return }
            data.sessions[i].snoozedUntil = updated.snoozedUntil
            data.sessions[i].snoozedAt = updated.snoozedAt
            data.sessions[i].snoozeWakeOn = updated.snoozeWakeOn
            data.sessions[i].snoozeKnownNeeds = updated.snoozeKnownNeeds
            data.sessions[i].snoozedForIdle = updated.snoozedForIdle
            data.sessions[i].snoozeEndedAt = updated.snoozeEndedAt
            data.sessions[i].snoozeHoldEndedAt = updated.snoozeHoldEndedAt
            data.sessions[i].lastSnoozeWakeAt = updated.lastSnoozeWakeAt
            data.sessions[i].lastSnoozeWakeReason = updated.lastSnoozeWakeReason
        }
    }

    nonisolated static func iso(_ date: Date) -> String {
        SharedISO8601.fractional.string(from: date)
    }
}

/// A session's snooze on `get-session`, `list-sessions` and MCP
/// `list_sessions` rows (crow#1828). Every kind carries them.
public enum SessionSnoozeJSON {
    public static let fieldNames = [
        "snoozed_until", "snoozed_at", "snooze_wake_on", "last_snooze_wake_at", "last_snooze_wake_reason",
        "snooze_woke", "snoozed_for_idle",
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
            // Crow set it aside after a week idle (crow#1987).
            "snoozed_for_idle": .bool(session.isSnoozed && session.snoozedForIdle),
        ]
    }
}
