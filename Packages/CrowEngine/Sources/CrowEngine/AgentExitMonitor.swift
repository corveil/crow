import CrowCore
import CrowTerminal
import Foundation

/// Why Crow called a session's agent exited (CROW-1540). Picks the
/// notification's wording.
public enum AgentExitReason: String, Sendable, Equatable {
    /// The agent was running and its pane fell back to a shell.
    case exited
    /// Crow typed a launch and no agent owned the pane within
    /// ``AgentExitMonitor/relaunchTimeout``.
    case relaunchTimedOut
    /// Auto-respond went to type a prompt and found a shell there.
    case promptHeld
}

/// Notices a work session's agent exiting to a bare shell and says so
/// (CROW-1540).
///
/// The agent runs inside the window's shell wrapper, so when it exits (Codex
/// updating itself in place, a crash, `/exit`) the pane stays up at `zsh`.
/// Nothing hook-driven sees that, and auto-respond and `crow send` used to
/// type into the shell. Every ``pollInterval`` this reads every pane's
/// foreground command in one tmux call (the same read `agent_state` uses) and,
/// per work-session agent terminal:
///
/// - **an agent owns the pane**: clears any exit mark, and once the agent is
///   idle lets one prompt that auto-respond held for the exit go out. It stays
///   in flight until the agent takes it: on Codex ``UsageLimitMonitor``
///   settles it (and requeues it if the turn hits the usage limit); on other
///   harnesses this monitor does;
/// - **a shell, after a launch that hasn't announced itself**: waits
///   ``relaunchTimeout`` from the launch, then marks the terminal exited and
///   notifies. It never relaunches on its own: Codex's update-and-exit would
///   just loop;
/// - **a shell otherwise**: marks the terminal exited once two samples in a
///   row agree. It notifies only when this `crowd` saw the agent running
///   first, so a restart doesn't announce every pane that was already dead
///   (auto-respond still announces one when it holds a prompt there).
///
/// A terminal whose deferred launch hasn't been typed yet (`.uninitialized`
/// through `.shellReady`) is at a shell by design and is skipped. The primary
/// Manager has its own monitor (`TmuxManagerExitMonitor`).
@MainActor
public final class AgentExitMonitor {
    public struct IO {
        /// One read of every bound pane's foreground command, or nil when
        /// tmux couldn't answer (no change is made then).
        public var paneCommands: @MainActor () -> [UUID: String]?
        public var now: @MainActor () -> Date

        public init(
            paneCommands: @escaping @MainActor () -> [UUID: String]?,
            now: @escaping @MainActor () -> Date
        ) {
            self.paneCommands = paneCommands
            self.now = now
        }

        public static var live: IO {
            IO(paneCommands: { TerminalRouter.paneCurrentCommands() }, now: { Date() })
        }
    }

    /// One shared poll for every work session, not a timer per terminal.
    public static let pollInterval: TimeInterval = 5
    /// How long a typed launch may leave the pane at a shell before the
    /// terminal is marked exited.
    public static let relaunchTimeout: TimeInterval = 60
    /// Consecutive shell samples before an exit outside a launch counts.
    static let shellSamplesToConfirm = 2

    private let appState: AppState
    private weak var autoRespond: AutoRespondCoordinator?
    private let io: IO

    /// Called once per exit it marks with a notification. The daemon wires it
    /// to the `agentExited` notification.
    public var onAgentExited: (@MainActor (UUID, SessionTerminal, AgentExitReason) -> Void)?

    /// Terminals this `crowd` has seen an agent running in.
    private var sawAgentRunning: Set<UUID> = []
    /// Consecutive shell samples per terminal.
    private var shellStreak: [UUID: Int] = [:]
    private var loop: Task<Void, Never>?

    public init(appState: AppState, autoRespond: AutoRespondCoordinator?, io: IO = .live) {
        self.appState = appState
        self.autoRespond = autoRespond
        self.io = io
    }

    /// Run ``tick()`` every ``pollInterval`` until ``stop()``. The loop holds
    /// the monitor strongly, as the daemon's other polls do: `crowd` keeps no
    /// reference to it.
    public func start() {
        loop?.cancel()
        loop = Task { [self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
                if Task.isCancelled { break }
                tick()
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    /// One pass over every live work session's agent terminal.
    public func tick() {
        guard let paneCommands = io.paneCommands() else { return }
        let now = io.now()
        var live: Set<UUID> = []
        for session in appState.sessions
        where !session.isManager && session.status != .completed && session.status != .archived {
            guard let terminal = appState.terminals(for: session.id).first(where: \.isManaged) else { continue }
            live.insert(terminal.id)
            check(session: session, terminal: terminal, paneCommands: paneCommands, now: now)
        }
        sawAgentRunning.formIntersection(live)
        shellStreak = shellStreak.filter { live.contains($0.key) }
        for id in appState.agentExitedTerminals.keys where !live.contains(id) {
            appState.clearAgentExited(terminalID: id)
        }
    }

    private func check(
        session: Session, terminal: SessionTerminal, paneCommands: [UUID: String], now: Date
    ) {
        let id = terminal.id
        guard let command = paneCommands[id]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !command.isEmpty else { return }

        if !AgentReadiness.paneIsShell(command) {
            sawAgentRunning.insert(id)
            shellStreak[id] = nil
            if appState.agentExitedTerminals[id] != nil {
                appState.clearAgentExited(terminalID: id)
                CrowLog.info("[AgentExit] session=\(session.id.uuidString) terminal=\(id.uuidString): an agent owns the pane again (\(command))")
            }
            releaseHeld(session: session, paneCommands: paneCommands, now: now)
            return
        }

        switch appState.terminalReadiness[id] {
        case .uninitialized?, .surfaceCreated?, .shellReady?:
            // The launch hasn't been typed yet: a shell is expected.
            shellStreak[id] = nil
            return
        case .failed?, .timedOut?, .agentLaunched?, nil:
            break
        }
        let streak = shellStreak[id, default: 0] + 1
        shellStreak[id] = streak
        guard appState.agentExitedTerminals[id] == nil else { return }

        let hook = appState.existingHookState(for: session.id)
        if hook?.agentLaunchPending == true, let launchedAt = hook?.agentLaunchedAt {
            guard now.timeIntervalSince(launchedAt) >= Self.relaunchTimeout else { return }
            mark(session: session, terminal: terminal, command: command, notify: true,
                 reason: .relaunchTimedOut, now: now)
            return
        }
        guard streak >= Self.shellSamplesToConfirm else { return }
        mark(session: session, terminal: terminal, command: command,
             notify: sawAgentRunning.contains(id), reason: .exited, now: now)
    }

    private func mark(
        session: Session, terminal: SessionTerminal, command: String,
        notify: Bool, reason: AgentExitReason, now: Date
    ) {
        let announce = appState.markAgentExited(terminalID: terminal.id, notify: notify, now: now)
        CrowLog.info("[AgentExit] session=\(session.id.uuidString) terminal=\(terminal.id.uuidString): agent not running, pane at \(command) (\(reason.rawValue))")
        if announce { onAgentExited?(session.id, terminal, reason) }
    }

    /// A delivered prompt the agent never acknowledged is given up on (not
    /// re-sent: a second paste could double it) after this.
    static let abandonAfter: TimeInterval = UsageLimitMonitor.abandonAfter

    /// Let one prompt held for the exit out, once the agent is back and idle.
    /// One at a time: the next waits until the agent took this one and is
    /// idle again.
    private func releaseHeld(session: Session, paneCommands: [UUID: String], now: Date) {
        guard let autoRespond else { return }
        settleInFlight(session: session, autoRespond: autoRespond, now: now)
        guard autoRespond.hasHeldPrompts(sessionID: session.id, reason: .agentExited),
              autoRespond.inFlightDeliveredAt(sessionID: session.id) == nil else { return }
        let state = AgentReadiness.state(
            AgentStateReport.inputs(for: session, appState: appState, paneCommands: paneCommands), now: now)
        guard state == .idle else { return }
        autoRespond.releaseNextHeld(sessionID: session.id, now: now, reason: .agentExited)
    }

    /// Settle a prompt this monitor released, on a harness
    /// ``UsageLimitMonitor`` doesn't watch: taken once the agent shows a
    /// prompt submit after the delivery, given up on after ``abandonAfter``.
    private func settleInFlight(session: Session, autoRespond: AutoRespondCoordinator, now: Date) {
        guard session.agentKind != .codex,
              autoRespond.inFlightReason(sessionID: session.id) == .agentExited,
              let deliveredAt = autoRespond.inFlightDeliveredAt(sessionID: session.id) else { return }
        if let prompted = appState.existingHookState(for: session.id)?.lastPromptAt, prompted >= deliveredAt {
            autoRespond.confirmInFlight(sessionID: session.id)
        } else if now.timeIntervalSince(deliveredAt) >= Self.abandonAfter {
            autoRespond.abandonInFlight(
                sessionID: session.id,
                reason: "the agent never acknowledged it within \(Int(Self.abandonAfter / 60)) minutes")
        }
    }
}
