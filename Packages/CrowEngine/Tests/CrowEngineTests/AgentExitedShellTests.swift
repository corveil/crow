import Foundation
import Testing
import CrowClaude
import CrowCore
import CrowIPC
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// CROW-1540: when a work session's agent exits, its pane drops back to a
/// shell. Auto-respond holds instead of typing into it, the card says
/// "exited", `crow send` refuses unless told to type into the shell, and a
/// relaunch restarts the agent that actually ran there. No tmux: the pane's
/// foreground command is stubbed.
@Suite("Agent exited to a shell (CROW-1540)")
@MainActor
struct AgentExitedShellTests {

    final class Pane: @unchecked Sendable {
        var command: String? = "claude"
        var delivered: [String] = []
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var exits: [(UUID, AgentExitReason)] = []
    }

    @MainActor
    struct Fixture {
        let appState: AppState
        let session: Session
        let terminal: SessionTerminal
        let pane: Pane
        let coordinator: AutoRespondCoordinator
        let monitor: AgentExitMonitor

        func transition(_ kind: PRStatusTransition.Kind, pr: Int) -> PRStatusTransition {
            PRStatusTransition(
                kind: kind, sessionID: session.id,
                prURL: "https://github.com/corveil/crow/pull/\(pr)", prNumber: pr)
        }

        func agentState(_ paneCommand: String? = nil) -> JSONValue? {
            let command = paneCommand ?? pane.command
            return AgentStateReport.fields(
                for: session, appState: appState,
                paneCommands: command.map { [terminal.id: $0] } ?? [:], now: pane.now)["agent_state"]
        }
    }

    func fixture(agent: AgentKind = .codex) -> Fixture {
        let appState = AppState()
        let session = Session(name: "work", kind: .work, agentKind: agent)
        appState.sessions = [session]
        let terminal = SessionTerminal(sessionID: session.id, name: "Codex", cwd: "/work", isManaged: true)
        appState.terminals[session.id] = [terminal]
        appState.terminalReadiness[terminal.id] = .agentLaunched
        appState.hookState(for: session.id).activityState = .idle
        let pane = Pane()
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(),
            settingsProvider: { AutoRespondSettings(respondToChangesRequested: true, respondToFailedChecks: true) },
            delivery: .init(
                canSend: { _ in true },
                deliver: { _, text in pane.delivered.append(text) },
                paneCommand: { _ in pane.command }))
        coordinator.onAgentExited = { id, _, reason in pane.exits.append((id, reason)) }
        let monitor = AgentExitMonitor(
            appState: appState, autoRespond: coordinator,
            io: .init(
                paneCommands: { pane.command.map { [terminal.id: $0] } ?? [:] },
                now: { pane.now }))
        monitor.onAgentExited = { id, _, reason in pane.exits.append((id, reason)) }
        return Fixture(appState: appState, session: session, terminal: terminal, pane: pane,
                       coordinator: coordinator, monitor: monitor)
    }

    // MARK: - Auto-respond

    @Test("Auto-respond into a shell sends nothing, holds every prompt, marks the agent exited and notifies once")
    func autoRespondHoldsAtAShell() {
        let f = fixture()
        f.pane.command = "zsh"
        f.coordinator.handle([
            f.transition(.checksFailing, pr: 1),
            f.transition(.changesRequested, pr: 1),
            f.transition(.checksFailing, pr: 2),
        ])
        #expect(f.pane.delivered.isEmpty, "a shell would run the prompt")
        #expect(f.coordinator.held[f.session.id]?.count == 3)
        #expect(f.coordinator.held[f.session.id]?.allSatisfy { $0.reason == .agentExited } == true)
        #expect(f.appState.agentExitedTerminals[f.terminal.id] != nil)
        #expect(f.agentState() == .string("exited"))
        #expect(f.pane.exits.count == 1, "one notification per exit, not per held prompt")
        #expect(f.pane.exits.first?.1 == .promptHeld)
    }

    @Test("The card still reads exited when tmux can't be read, once the exit is marked")
    func markSurvivesAnUnreadablePane() {
        let f = fixture()
        f.pane.command = "zsh"
        f.coordinator.handle([f.transition(.checksFailing, pr: 1)])
        f.pane.command = nil
        #expect(f.agentState() == .string("exited"))
    }

    @Test("An unknown pane command never holds a prompt")
    func unknownPaneSends() {
        let f = fixture()
        f.pane.command = nil
        f.coordinator.handle([f.transition(.checksFailing, pr: 1)])
        #expect(f.pane.delivered.count == 1)
        #expect(f.coordinator.held[f.session.id] == nil)
    }

    @Test("A held prompt is not released into a shell, by either release path")
    func releaseRechecksThePane() {
        let f = fixture()
        f.pane.command = "zsh"
        f.coordinator.handle([f.transition(.checksFailing, pr: 1)])
        #expect(f.coordinator.releaseNextHeld(sessionID: f.session.id) == false)
        #expect(f.coordinator.releaseNextHeld(sessionID: f.session.id, reason: .agentExited) == false)
        // A prompt held for the usage limit is re-checked the same way.
        f.coordinator.hold(.init(key: "limit", text: "x\n", heldAt: f.pane.now), sessionID: f.session.id)
        #expect(f.coordinator.releaseNextHeld(sessionID: f.session.id, reason: .usageLimit) == false)
        #expect(f.pane.delivered.isEmpty)
        #expect(f.coordinator.held[f.session.id]?.count == 2)
        #expect(f.pane.exits.count == 1)
    }

    @Test("A shell while a launch is still coming up holds the prompt without calling the agent exited")
    func shellDuringLaunchHoldsQuietly() {
        let f = fixture()
        f.appState.noteAgentLaunch(sessionID: f.session.id)
        f.pane.command = "zsh"
        f.coordinator.handle([f.transition(.checksFailing, pr: 1)])
        #expect(f.pane.delivered.isEmpty)
        #expect(f.coordinator.held[f.session.id]?.count == 1)
        #expect(f.appState.agentExitedTerminals.isEmpty)
        #expect(f.pane.exits.isEmpty)
    }

    @Test("A manual quick action into a shell is held and says why")
    func quickActionHeld() {
        let f = fixture()
        f.appState.links[f.session.id] = [SessionLink(
            sessionID: f.session.id, label: "PR #7",
            url: "https://github.com/corveil/crow/pull/7", linkType: .pr)]
        f.pane.command = "bash"
        let result = f.coordinator.dispatchManual(action: .fixChecks, sessionID: f.session.id)
        #expect(result == .heldForAgentExited)
        #expect(result.isHeld)
        #expect(result.skipReason?.contains("isn't running") == true)
        #expect(f.pane.delivered.isEmpty)
    }

    // MARK: - Exit monitor

    @Test("An agent seen running then exiting is marked once and notified once")
    func monitorDetectsAnExit() {
        let f = fixture()
        f.monitor.tick()  // codex running
        f.pane.command = "zsh"
        f.monitor.tick()
        #expect(f.appState.agentExitedTerminals.isEmpty, "one shell sample is not enough")
        f.monitor.tick()
        #expect(f.appState.agentExitedTerminals[f.terminal.id] != nil)
        f.monitor.tick()
        f.monitor.tick()
        #expect(f.pane.exits.map(\.1) == [.exited])
        #expect(f.agentState() == .string("exited"))
    }

    @Test("A pane already at a shell when crowd starts is marked without a notification; a held prompt then announces it")
    func monitorStartupExitIsSilent() {
        let f = fixture()
        f.pane.command = "zsh"
        f.monitor.tick()
        f.monitor.tick()
        #expect(f.appState.agentExitedTerminals[f.terminal.id] != nil)
        #expect(f.pane.exits.isEmpty)
        f.coordinator.handle([f.transition(.checksFailing, pr: 1)])
        #expect(f.pane.exits.map(\.1) == [.promptHeld])
    }

    @Test("A terminal whose launch hasn't been typed yet is not an exit")
    func monitorSkipsAPendingLaunch() {
        let f = fixture()
        f.appState.terminalReadiness[f.terminal.id] = .shellReady
        f.pane.command = "zsh"
        for _ in 0..<4 { f.monitor.tick() }
        #expect(f.appState.agentExitedTerminals.isEmpty)
    }

    @Test("A relaunch with no agent after the timeout is marked exited once and never retried")
    func monitorRelaunchTimeout() {
        let f = fixture()
        f.pane.command = "zsh"
        f.appState.noteAgentLaunch(sessionID: f.session.id)
        f.appState.hookState(for: f.session.id).agentLaunchedAt = f.pane.now
        f.monitor.tick()
        f.pane.now += AgentExitMonitor.relaunchTimeout - 1
        f.monitor.tick()
        #expect(f.agentState() == .string("starting"))
        #expect(f.appState.agentExitedTerminals.isEmpty)
        f.pane.now += 2
        f.monitor.tick()
        #expect(f.agentState() == .string("exited"))
        #expect(f.pane.exits.map(\.1) == [.relaunchTimedOut])
        for _ in 0..<5 {
            f.pane.now += AgentExitMonitor.pollInterval
            f.monitor.tick()
        }
        #expect(f.pane.exits.count == 1, "notified once")
        #expect(f.pane.delivered.isEmpty, "nothing typed: no automatic relaunch")
    }

    @Test("A relaunched agent clears the mark; held prompts go out one at a time, each once the last was taken and the agent is idle")
    func relaunchReleasesHeldPrompts() {
        let f = fixture(agent: .claudeCode)
        f.pane.command = "zsh"
        f.coordinator.handle([f.transition(.checksFailing, pr: 1), f.transition(.checksFailing, pr: 2)])
        #expect(f.coordinator.held[f.session.id]?.count == 2)

        // Relaunch: starting until its first hook, so nothing goes out yet.
        f.appState.noteAgentLaunch(sessionID: f.session.id)
        f.appState.hookState(for: f.session.id).agentLaunchedAt = f.pane.now
        f.pane.command = "claude"
        f.monitor.tick()
        #expect(f.appState.agentExitedTerminals.isEmpty)
        #expect(f.pane.delivered.isEmpty)

        // First hook, then the composer settles: idle.
        let hook = f.appState.hookState(for: f.session.id)
        hook.agentLaunchPending = false
        hook.agentAnnouncedAt = f.pane.now
        f.pane.now += AgentReadiness.composerSettle + 1
        f.monitor.tick()
        #expect(f.pane.delivered.count == 1)
        #expect(f.coordinator.held[f.session.id]?.count == 1)
        #expect(f.coordinator.inFlightDeliveredAt(sessionID: f.session.id) != nil, "in flight until taken")

        // Idle but not taken yet: the next waits.
        f.pane.now += 1
        f.monitor.tick()
        #expect(f.pane.delivered.count == 1)

        // The agent took it (a prompt submit after the delivery) and is working.
        hook.lastPromptAt = f.pane.now
        hook.activityState = .working
        f.monitor.tick()
        #expect(f.coordinator.inFlightDeliveredAt(sessionID: f.session.id) == nil)
        #expect(f.pane.delivered.count == 1)
        hook.activityState = .idle
        f.monitor.tick()
        #expect(f.pane.delivered.count == 2)
        #expect(f.coordinator.held[f.session.id] == nil)
    }

    @Test("A delivery the agent never acknowledges is given up on, not re-sent")
    func unacknowledgedDeliveryAbandoned() {
        let f = fixture(agent: .claudeCode)
        f.pane.command = "zsh"
        f.coordinator.handle([f.transition(.checksFailing, pr: 1), f.transition(.checksFailing, pr: 2)])
        f.pane.command = "claude"
        f.monitor.tick()
        #expect(f.pane.delivered.count == 1)
        f.pane.now += AgentExitMonitor.abandonAfter
        f.monitor.tick()  // abandons the first, sends the second
        #expect(f.pane.delivered.count == 2)
        #expect(f.pane.delivered[0] != f.pane.delivered[1])
    }

    // MARK: - Sharing the queue with UsageLimitMonitor (review)

    private func usageLimitMonitor(_ f: Fixture, paneText: String? = "") -> UsageLimitMonitor {
        UsageLimitMonitor(
            appState: f.appState, autoRespond: f.coordinator,
            io: .init(
                rolloutPath: { _ in nil }, readTail: { _ in nil },
                capture: { _ in paneText }, sendKeys: { _, _ in },
                now: { f.pane.now }, timeZone: TimeZone(identifier: "UTC")!))
    }

    @Test("UsageLimitMonitor keeps a non-Codex session's agent-exit holds and drops only its usage-limit ones")
    func usageLimitMonitorKeepsExitHolds() {
        let f = fixture(agent: .claudeCode)
        f.pane.command = "zsh"
        f.coordinator.handle([f.transition(.checksFailing, pr: 1)])
        f.coordinator.hold(.init(key: "limit", text: "x\n", heldAt: f.pane.now), sessionID: f.session.id)
        usageLimitMonitor(f).tick()
        #expect(f.coordinator.held[f.session.id]?.map(\.reason) == [.agentExited])
        #expect(f.pane.delivered.isEmpty)
    }

    @Test("UsageLimitMonitor drops everything held for a session that is gone")
    func usageLimitMonitorDropsGoneSessions() {
        let f = fixture(agent: .claudeCode)
        f.pane.command = "zsh"
        f.coordinator.handle([f.transition(.checksFailing, pr: 1)])
        f.appState.sessions[0].status = .completed
        usageLimitMonitor(f).tick()
        #expect(f.coordinator.held[f.session.id] == nil)
    }

    @Test("UsageLimitMonitor never releases an agent-exit hold on Codex, even with the limit clear")
    func usageLimitMonitorLeavesExitHoldsToTheExitMonitor() {
        let f = fixture(agent: .codex)
        f.pane.command = "zsh"
        f.coordinator.handle([f.transition(.checksFailing, pr: 1)])
        // The agent is back, but the exit mark is still set and the composer
        // hasn't settled: the exit monitor would wait.
        f.pane.command = "codex"
        f.appState.hookState(for: f.session.id).agentAnnouncedAt = f.pane.now
        usageLimitMonitor(f).tick()  // an empty pane reads as "limit clear"
        #expect(f.pane.delivered.isEmpty)
        #expect(f.coordinator.held[f.session.id]?.count == 1)
    }

    @Test("A prompt released after an exit that hits the usage limit is requeued, as a usage-limit hold")
    func exitReleaseRequeuedOnLimit() {
        let f = fixture(agent: .codex)
        f.pane.command = "zsh"
        f.coordinator.handle([f.transition(.checksFailing, pr: 1)])
        f.pane.command = "codex"
        f.monitor.tick()
        #expect(f.pane.delivered.count == 1)
        #expect(f.coordinator.inFlightReason(sessionID: f.session.id) == .agentExited)
        f.coordinator.requeueInFlight(sessionID: f.session.id)
        #expect(f.coordinator.held[f.session.id]?.map(\.reason) == [.usageLimit])
    }

    @Test("Completed sessions and Managers are not watched")
    func monitorScope() {
        let f = fixture()
        f.appState.sessions[0].status = .completed
        f.pane.command = "zsh"
        for _ in 0..<3 { f.monitor.tick() }
        #expect(f.appState.agentExitedTerminals.isEmpty)
    }

    // MARK: - Launch kind

    @Test("launchedAgentKind round-trips, and an old row decodes to nil")
    func launchedAgentKindCodable() throws {
        let row = SessionTerminal(sessionID: UUID(), cwd: "/w", isManaged: true, launchedAgentKind: .claudeCode)
        let data = try JSONEncoder().encode(row)
        #expect(try JSONDecoder().decode(SessionTerminal.self, from: data).launchedAgentKind == .claudeCode)

        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "launchedAgentKind")
        let old = try JSONSerialization.data(withJSONObject: object)
        #expect(try JSONDecoder().decode(SessionTerminal.self, from: old).launchedAgentKind == nil)
    }

    @Test("Relaunch uses the agent that ran in the pane, else the session's kind")
    func relaunchKind() {
        // The ticket's case: a Codex-kind session whose pane ran Claude Code.
        let session = Session(name: "w", kind: .work, agentKind: .codex)
        let claudePane = SessionTerminal(sessionID: session.id, cwd: "/w", isManaged: true, launchedAgentKind: .claudeCode)
        #expect(SessionService.relaunchAgentKind(terminal: claudePane, session: session) == .claudeCode)
        let oldRow = SessionTerminal(sessionID: session.id, cwd: "/w", isManaged: true)
        #expect(SessionService.relaunchAgentKind(terminal: oldRow, session: session) == .codex)
        #expect(SessionService.relaunchAgentKind(terminal: nil, session: session) == .codex)
    }

    @Test("A recorded kind that isn't registered is refused, not swapped for the session's agent, and nothing is typed into a live agent")
    func unregisteredKindRefused() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1540-kind-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let appState = AppState()
        let service = SessionService(store: JSONStore(directory: root.appendingPathComponent("store")), appState: appState)
        let session = Session(name: "w", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        appState.worktrees[session.id] = [SessionWorktree(
            sessionID: session.id, repoName: "crow", repoPath: root.path,
            worktreePath: root.path, branch: "feature/x", isPrimary: true)]
        let terminal = SessionTerminal(
            sessionID: session.id, cwd: root.path, isManaged: true,
            launchedAgentKind: AgentKind(rawValue: "not-installed-1540"))
        appState.terminals[session.id] = [terminal]
        appState.terminalReadiness[terminal.id] = .shellReady
        appState.autoLaunchTerminals.insert(terminal.id)

        let pane = Pane()
        service.paneNoticeSender = { _, text in pane.delivered.append(text) }

        // An agent still owns the pane (a warm adopt can report `.shellReady`
        // for it): nothing is typed, not even the notice, whose newline the
        // agent would submit as a prompt.
        service.paneCommandReader = { _ in "not-installed-1540" }
        service.launchAgent(terminalID: terminal.id)
        #expect(pane.delivered.isEmpty)
        #expect(appState.terminalReadiness[terminal.id] == .agentLaunched, "parked, not retried")

        // At a shell: the notice goes in, and no other agent is launched.
        appState.terminalReadiness[terminal.id] = .shellReady
        appState.autoLaunchTerminals.insert(terminal.id)
        service.paneCommandReader = { _ in "zsh" }
        service.launchAgent(terminalID: terminal.id)
        #expect(pane.delivered.count == 1)
        #expect(pane.delivered.first?.hasPrefix("echo '") == true)
        #expect(appState.sessions[0].launchedGateway == nil, "no Claude launch in its place")
        #expect(appState.terminalReadiness[terminal.id] == .agentLaunched, "parked, not retried")
        let message = AgentLaunchController.unregisteredKindMessage(AgentKind(rawValue: "x`rm -rf`"))
        #expect(!message.contains("`"), "typed into a shell: no command substitution")
    }

    @Test("A pasted launch records the kind on the terminal row")
    func prepareTerminalRecordsKind() throws {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1540-prep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let appState = AppState()
        let service = SessionService(store: JSONStore(directory: root.appendingPathComponent("store")), appState: appState)
        let session = Session(name: "m", kind: .manager, agentKind: .claudeCode)
        appState.sessions = [session]
        service.terminalRegistrar = { _ in
            TmuxBinding(socketPath: root.appendingPathComponent("t.sock").path, sessionName: "s", windowIndex: 1)
        }
        let prepared = service.prepareTerminal(
            SessionTerminal(sessionID: session.id, cwd: root.path, command: "claude --continue"),
            trackReadiness: false)
        #expect(prepared.launchedAgentKind == .claudeCode)
    }
}

/// CROW-1540: the CLI `send` path refuses a managed terminal at a shell unless
/// `allow_shell`; MCP's refusal is unchanged.
@Suite("send into an exited agent's shell (CROW-1540)")
@MainActor
struct SendIntoShellTests {
    final class Pane {
        var command: String? = "zsh"
        var received: [String] = []
    }

    struct Fixture {
        let handler: CommandRouter.Handler
        let appState: AppState
        let session: Session
        let managed: SessionTerminal
        let plain: SessionTerminal
        let pane: Pane
        let root: URL
    }

    private func fixture(sessionKind: AgentKind = .claudeCode) throws -> Fixture {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1540-send-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(
            at: cwd.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let appState = AppState()
        let store = JSONStore(directory: root.appendingPathComponent("store"))
        let service = SessionService(store: store, appState: appState)
        let session = Session(name: "w", kind: .work, agentKind: sessionKind)
        let managed = SessionTerminal(sessionID: session.id, cwd: cwd.path, isManaged: true)
        let plain = SessionTerminal(sessionID: session.id, name: "Shell", cwd: cwd.path, isManaged: false)
        appState.sessions = [session]
        appState.terminals[session.id] = [managed, plain]
        let pane = Pane()
        let handlers = makeEngineTerminalHandlers(
            appState: appState, store: store, sessionService: service, telemetryPort: nil, devRoot: root.path,
            deliverText: { _, text in pane.received.append(text) },
            paneCommands: { [managed, plain] in
                pane.command.map { [managed.id: $0, plain.id: $0] } ?? [:]
            })
        return Fixture(handler: try #require(handlers["send"]), appState: appState, session: session,
                       managed: managed, plain: plain, pane: pane, root: root)
    }

    private func send(
        _ f: Fixture, _ text: String, terminal: SessionTerminal? = nil, allowShell: Bool = false
    ) async throws -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "session_id": .string(f.session.id.uuidString),
            "terminal_id": .string((terminal ?? f.managed).id.uuidString),
            "text": .string(text),
        ]
        if allowShell { params["allow_shell"] = .bool(true) }
        return try await f.handler(params)
    }

    @Test("A prompt to a managed terminal at a shell is an error, and nothing is typed")
    func refusedAtAShell() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        do {
            _ = try await send(f, "fix `<base>` please\n")
            Issue.record("expected a refusal")
        } catch {
            #expect("\(error)".contains("--allow-shell"))
            #expect("\(error)".contains("at a shell"))
        }
        #expect(f.pane.received.isEmpty)
    }

    @Test("allow_shell types into the shell")
    func allowShellSends() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let result = try await send(f, "ls\n", allowShell: true)
        #expect(result == ["sent": .bool(true)])
        #expect(f.pane.received == ["ls\n"])
    }

    @Test("A plain Shell tab is not checked")
    func plainTerminalSends() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await send(f, "ls\n", terminal: f.plain)
        #expect(f.pane.received == ["ls\n"])
    }

    @Test("When tmux can't say what the pane runs, the CLI still sends")
    func unknownPaneSends() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.pane.command = nil
        _ = try await send(f, "hi\n")
        #expect(f.pane.received == ["hi\n"])
    }

    @Test("A prompt to a running agent goes through")
    func agentRunningSends() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.pane.command = "claude"
        _ = try await send(f, "hi\n")
        #expect(f.pane.received == ["hi\n"])
    }

    @Test("A launch typed into the shell is allowed, prepares the agent it names, and records its kind")
    func launchIntoShellRecordsKind() async throws {
        // A Codex-kind session recovered with Claude Code, as in the ticket.
        let f = try fixture(sessionKind: .codex)
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await send(f, "claude --continue\n")
        #expect(f.pane.received.count == 1)
        #expect(f.appState.terminals[f.session.id]?.first?.launchedAgentKind == .claudeCode)
        #expect(f.appState.sessions[0].launchedGateway?.agentKind == .claudeCode)
    }

    @Test("Prose that starts with an agent's name is refused at a shell, backticks and all")
    func proseStartingWithAgentRefused() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        for text in ["claude the failure is in `swift test`\n", "claude fix it\n", "claude --continue; rm -rf x\n",
                     "claude $(whoami)\n", "claude --continue && echo hi\n"] {
            do {
                _ = try await send(f, text)
                Issue.record("expected a refusal for \(text)")
            } catch {
                #expect("\(error)".contains("--allow-shell"))
            }
        }
        #expect(f.pane.received.isEmpty)
        #expect(f.appState.sessions[0].launchedGateway == nil)
    }

    @Test("What counts as a bare launch")
    func bareLaunch() {
        let claude = ClaudeCodeAgent()
        for ok in ["claude --continue", "claude --continue\n", "claude", "/opt/bin/claude --resume abc-123",
                   "claude resume", "export ANTHROPIC_BASE_URL='https://gw.example' && claude --continue",
                   "FOO=bar && claude -c"] {
            #expect(EngineSendPaneGuard.isBareLaunch(ok, agent: claude), "\(ok)")
        }
        for bad in ["claude the failure is in `swift test`", "claude fix the bug", "claude --continue\nls",
                    "claude --continue | tee x", "claude > out", "claude 'hi'", "echo claude",
                    "export X=$(id) && claude", "claude --continue && rm -rf x", "claudette --continue"] {
            #expect(!EngineSendPaneGuard.isBareLaunch(bad, agent: claude), "\(bad)")
        }
    }

    @Test("allow_shell still prepares a launch line too complex to pass as bare")
    func allowShellPreparesComplexLaunch() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await send(f, "claude --continue 2>/dev/null\n", allowShell: true)
        #expect(f.pane.received.count == 1)
        #expect(f.appState.terminals[f.session.id]?.first?.launchedAgentKind == .claudeCode)
    }

    @Test("Launch text into a pane an agent owns goes in as plain text, not as a launch")
    func launchOnTopOfAnAgentIsNotALaunch() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.pane.command = "claude"
        _ = try await send(f, "claude --continue\n")
        #expect(f.pane.received == ["claude --continue\n"])
        #expect(f.appState.sessions[0].launchedGateway == nil)
        #expect(f.appState.terminalReadiness[f.managed.id] == nil)
        #expect(f.appState.terminals[f.session.id]?.first?.launchedAgentKind == nil)
    }

    @Test("MCP send_prompt still refuses a shell, allow_shell or not")
    func mcpUnchanged() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let caller = MCPCaller(kind: .oauth, credentialID: UUID(), tokenID: UUID(),
                               label: "Claude", tokenPrefix: "AbCd1234")
        do {
            _ = try await f.handler([
                "session_id": .string(f.session.id.uuidString),
                "text": .string("hi"),
                "allow_shell": .bool(true),
                MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "send_prompt").json,
            ])
            Issue.record("expected a refusal")
        } catch {
            #expect("\(error)".contains("at a shell"))
        }
        #expect(f.pane.received.isEmpty)
    }
}
