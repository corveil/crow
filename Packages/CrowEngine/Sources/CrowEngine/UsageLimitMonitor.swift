import CrowCodex
import CrowCore
import CrowTerminal
import Foundation

/// Notices a Codex session stopping at its account's usage limit, shows it on
/// the card, and lets held auto-respond prompts out once it resets
/// (CROW-1541).
///
/// Codex fires no `Stop` hook on a turn that fails at the limit, so nothing
/// hook-driven ever moves the card: it stayed Working, or Done from the turn
/// before. And text typed into the pane meanwhile is lost (see
/// ``AgentUsageLimit``). So every ``tickInterval`` this reads, per live Codex
/// session:
///
/// 1. **The rollout** (structured, preferred): the thread's
///    `rollout-…-<id>.jsonl`, found from the session's recorded
///    `harnessConversationID`. Only its tail is read, and only when its size or
///    mtime moved. ``CodexUsageLimit/rolloutState(tail:timeZone:)`` gives the
///    latest turn's state and the exhausted window's exact reset time.
/// 2. **The pane** (fallback), when no rollout can be found:
///    ``CodexUsageLimit/paneLimit(screen:observedAt:timeZone:)``, anchored to
///    the TUI's error cell so a conversation *about* usage limits never
///    matches.
///
/// A reading at the limit sets ``SessionHookState/usageLimit`` and moves the
/// card to `.waiting` (the same error bucket as an interrupted turn, so jobs
/// and reviews stay open and nothing announces "Done"). It clears when the
/// agent runs again (hook events, in the `hook-event` handler; a newer turn in
/// the rollout here), or when the reset time passes. With no reset time it
/// stays until the agent runs again, and a held prompt is tried as a probe on
/// a bounded backoff (``probeDelays``), never in a tight loop.
///
/// Held prompts go out one at a time through
/// ``AutoRespondCoordinator/releaseNextHeld(sessionID:now:)``, after pressing
/// Esc on Codex's "Approaching rate limits" picker if it's open (its
/// highlighted answer switches the model). Each delivered prompt stays in
/// flight until the rollout or hooks show the agent took it, or it is put back
/// if the limit hits again. The queue lives in memory: a `crowd` restart drops
/// held prompts, though the card state is read back on the first pass.
@MainActor
public final class UsageLimitMonitor {

    /// The reads and writes the monitor needs. Injected so tests can drive it
    /// with captured text and a fake clock.
    struct IO: Sendable {
        /// The session's Codex rollout path, or nil when it can't be found.
        var rolloutPath: @MainActor (Session) -> String?
        /// Size, mtime and the last ``tailBytes`` of a file.
        var readTail: @Sendable (String) -> (signature: String, text: String)?
        var capture: @MainActor (UUID) -> String?
        var sendKeys: @MainActor (UUID, [String]) throws -> Void
        var now: @Sendable () -> Date
        var timeZone: TimeZone

        static let live = IO(
            rolloutPath: { session in
                HarnessTranscriptLocator.path(
                    kind: .codex, conversationID: session.harnessConversationID, cwd: "")
            },
            readTail: { UsageLimitMonitor.readTail(path: $0) },
            capture: { TmuxBackend.shared.captureVisibleText(id: $0) },
            sendKeys: { try TmuxBackend.shared.sendKeys(id: $0, keys: $1) },
            now: { Date() },
            timeZone: .current)
    }

    static let tickInterval: TimeInterval = 10
    /// How much of the rollout's end is read. A usage-limit turn writes a few
    /// small events; this covers them with room to spare.
    nonisolated static let tailBytes = 128 * 1024
    /// Recheck schedule for a limit with no reset time, from when it was hit:
    /// a held prompt is tried as a probe at each step, then hourly.
    static let probeDelays: [TimeInterval] = [5 * 60, 10 * 60, 20 * 60, 40 * 60, 60 * 60]
    /// A delivered prompt counts as taken once the agent acknowledged it and
    /// this long passed without the limit coming back.
    static let confirmAfter: TimeInterval = 60
    /// A delivered prompt the agent never acknowledged is given up on (not
    /// re-sent: a second paste could double it in the composer) after this.
    static let abandonAfter: TimeInterval = 10 * 60
    /// Esc presses on the rate-limit picker before leaving it to the operator.
    static let maxPickerDismissals = 3
    /// A limit with no reset time older than this is not shown. Codex's
    /// longest window is weekly.
    static let staleWithoutReset: TimeInterval = 7 * 24 * 3600
    /// A pane read this soon after a prompt submit may still show the last
    /// failed turn's banner before the TUI draws the new prompt: skip it.
    static let paneSettleAfterPrompt: TimeInterval = 5

    /// Whether `limit` is over by time: its reset passed, or it has no reset
    /// time and is older than ``staleWithoutReset``.
    static func isOver(_ limit: AgentUsageLimit, at now: Date) -> Bool {
        limit.hasReset(at: now)
            || (limit.resetsAt == nil && now.timeIntervalSince(limit.detectedAt) > staleWithoutReset)
    }

    private let appState: AppState
    private weak var autoRespond: AutoRespondCoordinator?
    private let io: IO

    /// Rollout path per Codex thread id: finding it walks the date tree.
    private var pathCache: [String: String] = [:]
    /// Per-rollout cache: the signature it was read at and what it said.
    private var rolloutCache: [String: (signature: String, state: CodexUsageLimit.RolloutState)] = [:]
    /// The last limit reading applied per session. A hook can clear the limit
    /// before the rollout moves; re-reading the same limit must not set it
    /// again (``AgentUsageLimit/isSameLimit(as:)``).
    private var lastApplied: [UUID: AgentUsageLimit] = [:]
    /// Probes made for the current limit without a reset time.
    private var probes: [UUID: Int] = [:]
    /// When the backoff started: the first limit's `detectedAt`. A probe that
    /// hits the limit again is a new turn (a new limit) but the same backoff,
    /// so the schedule keeps counting from here.
    private var probeAnchor: [UUID: Date] = [:]
    private var pickerDismissals: [UUID: Int] = [:]
    private var loop: Task<Void, Never>?

    public convenience init(appState: AppState, autoRespond: AutoRespondCoordinator?) {
        self.init(appState: appState, autoRespond: autoRespond, io: .live)
    }

    init(appState: AppState, autoRespond: AutoRespondCoordinator?, io: IO) {
        self.appState = appState
        self.autoRespond = autoRespond
        self.io = io
    }

    /// Read once now, then run ``tick()`` every ``tickInterval`` until
    /// cancelled. The first pass is synchronous: after a `crowd` restart the
    /// board poll's first refresh re-emits transitions for PRs that are
    /// already failing, and auto-respond holds them only if the limit is
    /// already known, so the daemon starts this before that poll.
    ///
    /// The loop holds the monitor strongly, the way the daemon's other polls
    /// hold their controllers: `crowd` starts it and keeps no reference, so a
    /// weak capture would end the loop as soon as this returns. ``stop()``
    /// ends the loop and lets the monitor go.
    public func start() {
        loop?.cancel()
        tick()
        loop = Task { [self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.tickInterval * 1_000_000_000))
                if Task.isCancelled { break }
                tick()
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    /// One pass over every live Codex session in a terminal. A Codex session
    /// on the SDK runtime (crow#1872) is skipped: its runner reports its own
    /// limit, and it has no pane to read or press Esc in.
    public func tick() {
        let now = io.now()
        let live = appState.sessions.filter { session in
            Self.watches(session) && session.status != .completed && session.status != .archived
        }
        for session in live {
            check(session, now: now)
        }
        // A session handed off to another harness isn't limited by Codex's
        // account any more.
        // An SDK session's limit is the runtime's own (#1621): its status
        // publisher sets and clears it. A Codex session moved to the SDK
        // drops what this monitor applied while it ran in a terminal.
        for session in appState.sessions where !Self.watches(session) {
            if let state = appState.existingHookState(for: session.id), state.usageLimit != nil,
               state.usageLimit?.source != .runtime {
                CrowLog.info("[UsageLimit] session=\(session.id.uuidString) cleared: no longer a terminal Codex session")
                Self.endLimit(on: state)
            }
        }
        // Sessions that went away (deleted, completed) keep nothing.
        let liveIDs = Set(live.map(\.id))
        for id in Set(lastApplied.keys).union(probes.keys).subtracting(liveIDs) {
            forget(id)
        }
        // Held prompts: a session that is gone keeps nothing. A live session
        // that isn't Codex has no usage limit to wait out, so only its
        // usage-limit holds go; a prompt held because its agent exited
        // (CROW-1540) waits for ``AgentExitMonitor`` whatever the harness. An
        // SDK session's limit is the one its runner reports on the runner
        // board (``AgentRunnerInfo/usageLimit``, not this hook state), and
        // auto-respond releases what it held for it (crow#1623).
        if let autoRespond {
            let open = appState.sessions.filter { $0.status != .completed && $0.status != .archived }
            let present = Set(open.map(\.id))
            let onRuntime = Set(open.filter { $0.agentRuntime == .sdk }.map(\.id))
            for id in autoRespond.sessionsWithHeldPrompts {
                if !present.contains(id) {
                    autoRespond.dropHeld(sessionID: id)
                } else if !liveIDs.contains(id), !onRuntime.contains(id) {
                    autoRespond.dropHeld(sessionID: id, reason: .usageLimit)
                }
            }
        }
    }

    /// Whether this monitor reads `session`'s rollout and pane: a Codex
    /// session on the terminal runtime.
    nonisolated static func watches(_ session: Session) -> Bool {
        session.agentKind == .codex && session.agentRuntime != .sdk
    }

    /// Clear the limit and undo the `.waiting` that applying it set. Codex
    /// fires no `Stop` for the limited turn, so nothing else moves activity on:
    /// left `.waiting` with no notification and no stop stamp, readiness reads
    /// it as a permission prompt (`waiting_permission`), MCP writes refuse and
    /// the sidebar pulses Waiting. `.idle`, not `.done`, so a job stays open.
    /// A real prompt (a pending notification) or a new turn keeps its state.
    static func endLimit(on state: SessionHookState) {
        state.usageLimit = nil
        if state.activityState == .waiting, state.pendingNotification == nil {
            state.activityState = .idle
        }
    }

    private func forget(_ id: UUID) {
        lastApplied[id] = nil
        probes[id] = nil
        probeAnchor[id] = nil
        pickerDismissals[id] = nil
    }

    // MARK: - One session

    private func check(_ session: Session, now: Date) {
        guard let terminal = AgentStateReport.agentTerminal(for: session, appState: appState) else { return }
        let state = appState.hookState(for: session.id)
        if let current = state.usageLimit, Self.isOver(current, at: now) {
            CrowLog.info("[UsageLimit] session=\(session.id.uuidString) cleared: reset time passed")
            Self.endLimit(on: state)
        }

        // Read the limit: rollout first, pane only when there's no rollout.
        var rollout: CodexUsageLimit.RolloutState?
        let reading: Reading
        if let path = rolloutPath(for: session), let read = readRollout(path) {
            rollout = read
            switch read.phase {
            case .usageLimited(let limit): reading = .limited(limit)
            case .active, .completed: reading = .clear
            case .unknown: reading = .none
            }
        } else if let prompted = state.lastPromptAt,
                  now.timeIntervalSince(prompted) < Self.paneSettleAfterPrompt {
            reading = .none
        } else if let screen = io.capture(terminal.id) {
            if var limit = CodexUsageLimit.paneLimit(
                screen: screen, observedAt: now, timeZone: io.timeZone) {
                // The pane can't tell one failed turn from the next, so a
                // prompt submitted since the last reading makes it a new one.
                limit.turnID = "prompt@\(state.lastPromptAt?.timeIntervalSince1970 ?? 0)"
                reading = .limited(limit)
            } else {
                reading = .clear
            }
        } else {
            reading = .none
        }

        apply(reading, sessionID: session.id, state: state, now: now)
        settleInFlight(sessionID: session.id, state: state, rollout: rollout, now: now)
        releaseIfDue(
            sessionID: session.id, terminalID: terminal.id, state: state,
            limitIsOver: limitIsOver(reading, sessionID: session.id, now: now), now: now)
    }

    private enum Reading {
        case limited(AgentUsageLimit)
        /// The agent ran after any limit (or never hit one).
        case clear
        /// Nothing could be read this pass: leave the state alone.
        case none
    }

    private func apply(_ reading: Reading, sessionID: UUID, state: SessionHookState, now: Date) {
        switch reading {
        case .none:
            return
        case .clear:
            if let current = state.usageLimit {
                CrowLog.info("[UsageLimit] session=\(sessionID.uuidString) cleared: the agent ran again (\(current.source.rawValue))")
                Self.endLimit(on: state)
            }
            // The banner is gone, so the next one is a new limit even when its
            // text matches: Codex's same-day reset is a bare clock time, and
            // tomorrow's "6:06 PM" reads the same as today's. (A rollout limit
            // keeps its turn id, so it needs no forgetting.)
            if lastApplied[sessionID]?.source == .pane {
                lastApplied[sessionID] = nil
            }
            // A probe's own turn shows as running before it fails or settles:
            // keep the backoff until the probe is confirmed.
            if autoRespond?.inFlightDeliveredAt(sessionID: sessionID) == nil {
                probes[sessionID] = nil
                probeAnchor[sessionID] = nil
            }
            pickerDismissals[sessionID] = nil
        case .limited(let reading):
            // Over already (a past turn's limit read back after a restart):
            // nothing to show. A live one that runs out is cleared in `check`.
            if Self.isOver(reading, at: now) { return }
            if let current = state.usageLimit, current.isSameLimit(as: reading) { return }
            // A re-read of the limit already seen keeps the first reading, so
            // a pane banner's time stays anchored to when it first appeared.
            let previous = lastApplied[sessionID]
            let isNew = previous.map { !$0.isSameLimit(as: reading) } ?? true
            // The pane can't tell turns apart, so a submit gives the same
            // banner a new turn id, and its bare "6:06 PM" read after 6:06 PM
            // rolls to tomorrow. Codex keeps the cell up until the new turn
            // draws, so the same banner text as a limit that already reset is
            // that limit, not a new one: leave it cleared. Only until the pane
            // reads clear: that forgets it, so a later banner with the same
            // clock time (the next day's) is a new limit.
            if isNew, let previous, previous.source == .pane, reading.source == .pane,
               previous.message == reading.message, Self.isOver(previous, at: now) {
                return
            }
            let limit = isNew ? reading : previous!
            // The kept reading can be past its reset even when the fresh one
            // isn't: a pane banner's bare "6:06 PM" read after 6:06 PM rolls to
            // tomorrow. Codex leaves the banner up until the next turn, which
            // the held prompt starts, so a limit over by time stays cleared.
            if Self.isOver(limit, at: now) { return }
            // A prompt the agent accepted after the limit was hit means it is
            // running again (the rollout shows the new turn on the next pass).
            // Anything else that cleared the limit (a relaunch, `SessionStart`,
            // a late `PostToolUse`) leaves it in force: put it back. Codex runs
            // `UserPromptSubmit` synchronously before the turn's request, so the
            // limited turn's own prompt always lands before `detectedAt`.
            if let prompted = state.lastPromptAt, prompted > limit.detectedAt { return }
            lastApplied[sessionID] = limit
            state.usageLimit = limit
            state.activityState = .waiting
            state.lastToolActivity = nil
            // The probe Crow sent hit the limit again: a new turn, but the same
            // backoff, so it moves on to the next step instead of restarting.
            let probeFailed = isNew && limit.resetsAt == nil && probes[sessionID, default: 0] > 0
                && autoRespond?.inFlightDeliveredAt(sessionID: sessionID).map { limit.detectedAt >= $0 } == true
            if probeFailed {
                pickerDismissals[sessionID] = nil
                CrowLog.info("[UsageLimit] session=\(sessionID.uuidString) probe \(probes[sessionID, default: 0]) hit the usage limit again; backing off")
            } else if isNew {
                probes[sessionID] = nil
                probeAnchor[sessionID] = limit.detectedAt
                pickerDismissals[sessionID] = nil
                let until = limit.resetsAt.map { ISO8601DateFormatter().string(from: $0) } ?? "unknown"
                CrowLog.info("[UsageLimit] session=\(sessionID.uuidString) at its usage limit (\(limit.source.rawValue)); resets \(until)")
            } else {
                CrowLog.info("[UsageLimit] session=\(sessionID.uuidString) still at its usage limit; restored after a clear")
            }
        }
    }

    // MARK: - Held prompts

    /// Decide the in-flight held prompt's fate: taken, hit the limit again,
    /// or never acknowledged.
    private func settleInFlight(
        sessionID: UUID, state: SessionHookState,
        rollout: CodexUsageLimit.RolloutState?, now: Date
    ) {
        guard let autoRespond, let deliveredAt = autoRespond.inFlightDeliveredAt(sessionID: sessionID) else { return }
        if let limit = state.usageLimit, limit.detectedAt >= deliveredAt {
            autoRespond.requeueInFlight(sessionID: sessionID)
            return
        }
        if let rollout, rollout.phase == .completed,
           let started = rollout.turnStartedAt, started >= deliveredAt {
            autoRespond.confirmInFlight(sessionID: sessionID)
            return
        }
        if state.usageLimit == nil, let prompted = state.lastPromptAt, prompted >= deliveredAt,
           now.timeIntervalSince(deliveredAt) >= Self.confirmAfter {
            autoRespond.confirmInFlight(sessionID: sessionID)
            return
        }
        if now.timeIntervalSince(deliveredAt) >= Self.abandonAfter {
            autoRespond.abandonInFlight(
                sessionID: sessionID,
                reason: "the agent never acknowledged it within \(Int(Self.abandonAfter / 60)) minutes")
        }
    }

    /// Whether this pass has positive evidence the limit is over: the agent
    /// ran a later turn, or the limit's reset time passed. A cleared
    /// ``SessionHookState/usageLimit`` alone is not evidence (a relaunch or a
    /// `SessionStart` clears it too), and nothing read is not either.
    private func limitIsOver(_ reading: Reading, sessionID: UUID, now: Date) -> Bool {
        switch reading {
        case .clear: return true
        case .limited(let limit): return Self.isOver(lastApplied[sessionID] ?? limit, at: now)
        case .none: return lastApplied[sessionID].map { Self.isOver($0, at: now) } ?? false
        }
    }

    /// Send the next held prompt once the limit is over (or a probe is due),
    /// the agent isn't mid-turn or blocked, and nothing is in flight.
    private func releaseIfDue(
        sessionID: UUID, terminalID: UUID, state: SessionHookState, limitIsOver: Bool, now: Date
    ) {
        // Only prompts held for the limit: one held because the agent exited
        // waits for ``AgentExitMonitor`` to see the agent idle (CROW-1540).
        guard let autoRespond, autoRespond.hasHeldPrompts(sessionID: sessionID, reason: .usageLimit),
              autoRespond.inFlightDeliveredAt(sessionID: sessionID) == nil else { return }
        var probing = false
        if let limit = state.usageLimit {
            // A limit past its reset time was cleared in `check`, so one still
            // set here is live: only a backoff probe may go.
            guard limit.resetsAt == nil, probeDue(sessionID: sessionID, limit: limit, now: now) else { return }
            probing = true
        } else if !limitIsOver {
            return
        }
        guard state.activityState != .working, state.pendingNotification == nil else { return }

        // Codex's rate-limit picker takes typed text, and its highlighted
        // answer switches the model: back out of it first, then send on the
        // next pass once it's gone.
        if let screen = io.capture(terminalID), CodexUsageLimit.isRateLimitPicker(screen: screen) {
            let count = pickerDismissals[sessionID, default: 0]
            guard count < Self.maxPickerDismissals else { return }
            pickerDismissals[sessionID] = count + 1
            CrowLog.info("[UsageLimit] session=\(sessionID.uuidString): closing Codex's rate-limit picker (Esc) before sending a held prompt")
            try? io.sendKeys(terminalID, ["Escape"])
            return
        }
        if autoRespond.releaseNextHeld(sessionID: sessionID, now: now, reason: .usageLimit), probing {
            probes[sessionID, default: 0] += 1
        }
    }

    /// Whether the next backoff probe is due for a limit with no reset time:
    /// 5, 15, 35 and 75 minutes after the backoff started, then hourly.
    func probeDue(sessionID: UUID, limit: AgentUsageLimit, now: Date) -> Bool {
        let done = probes[sessionID, default: 0]
        var elapsed: TimeInterval = 0
        for step in 0...done {
            elapsed += Self.probeDelays[min(step, Self.probeDelays.count - 1)]
        }
        let anchor = probeAnchor[sessionID] ?? limit.detectedAt
        return now >= anchor.addingTimeInterval(elapsed)
    }

    // MARK: - Rollout reads

    private func rolloutPath(for session: Session) -> String? {
        guard let id = session.harnessConversationID, !id.isEmpty else { return nil }
        if let cached = pathCache[id] { return cached }
        guard let path = io.rolloutPath(session) else { return nil }
        pathCache[id] = path
        return path
    }

    private func readRollout(_ path: String) -> CodexUsageLimit.RolloutState? {
        guard let read = io.readTail(path) else {
            // Moved or deleted: look it up again next pass.
            pathCache = pathCache.filter { $0.value != path }
            rolloutCache[path] = nil
            return nil
        }
        if let cached = rolloutCache[path], cached.signature == read.signature {
            return cached.state
        }
        let state = CodexUsageLimit.rolloutState(tail: read.text, timeZone: io.timeZone)
        rolloutCache[path] = (read.signature, state)
        return state
    }

    /// Size + mtime as a change signature, and the file's last ``tailBytes``.
    /// `attributesOfItem`, not `URL.resourceValues`, which caches per URL.
    nonisolated static func readTail(path: String) -> (signature: String, text: String)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value else { return nil }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.readToEnd() else { return nil }
        return ("\(size)@\(mtime)", String(decoding: data, as: UTF8.self))
    }
}
