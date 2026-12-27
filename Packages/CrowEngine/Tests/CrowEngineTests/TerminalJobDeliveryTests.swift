import Foundation
import Testing
import CrowCore
import CrowPersistence
@testable import CrowEngine

/// crow#1987: the prompts a scheduled job's terminal run still has to send.
/// They wait while the session is set aside with no end time, go on when that
/// ends, also after a crowd restart, and are dropped when the session is
/// finished. A restart here is a new `JobScheduler` over an `AppState` read
/// back from the store. Prompts go to a recorder, never to tmux.
@Suite("Terminal job prompts (crow#1987)")
@MainActor
struct TerminalJobDeliveryTests {
    @MainActor
    final class Crow {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-1987-job-\(UUID().uuidString)")
        let id = UUID()
        let terminal: SessionTerminal
        var createdAt = Date()
        private(set) var appState = AppState()
        private(set) var service: SessionService!
        private(set) var scheduler: JobScheduler!
        private(set) var sent: [String] = []
        /// Called as a prompt is sent, before the scheduler looks at the next.
        var onSend: () -> Void = {}
        /// What the agent's pane runs. Nil: tmux doesn't say.
        var pane: String? = "claude"
        /// Whether the next launch comes up. One that doesn't stays pending.
        var launchWorks = true
        /// tmux refuses this many pastes.
        var refusals = 0
        struct Refused: Error {}

        init() {
            terminal = SessionTerminal(sessionID: id, name: "Agent", cwd: "/tmp", isManaged: true)
            boot()
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        /// A crowd starting: nothing in memory but what the store has, and the
        /// agent's window still there.
        func boot() {
            appState = AppState()
            let store = JSONStore(directory: directory)
            appState.sessions = store.data.sessions
            appState.terminals = [id: [terminal]]
            appState.terminalReadiness[terminal.id] = .agentLaunched
            service = SessionService(store: store, appState: appState)
            scheduler = JobScheduler(appState: appState, sessionService: service)
            scheduler.promptGap = 0.02
            scheduler.finishSettleDelay = 0
            scheduler.sendPrompt = { [unowned self] terminal, text in
                #expect(terminal.id == self.terminal.id)
                if self.refusals > 0 {
                    self.refusals -= 1
                    throw Refused()
                }
                self.sent.append(text)
                self.onSend()
            }
            scheduler.paneCommands = { [unowned self] in self.pane.map { [self.terminal.id: $0] } ?? [:] }
        }

        /// Run a job with these prompts. The first launches the agent.
        func run(_ prompts: [String] = ["one", "two", "three"], held: Bool = false) async throws {
            let job = JobConfig(
                name: "nightly", workspace: "w", repo: "o/r", prompts: prompts, schedule: .interval(seconds: 86400))
            scheduler.jobsProvider = { [job] }
            scheduler.devRootProvider = { [directory] in directory.path }
            scheduler.launchJob = { [unowned self] _, _, _, _ in
                var session = Session(id: self.id, name: "job-nightly", kind: .job, createdAt: self.createdAt)
                if held { session.snoozedUntil = SessionSnooze.indefiniteUntil }
                self.appState.sessions.append(session)
                self.service.store.mutate { $0.sessions.append(session) }
                self.launch()
                return JobLaunch(sessionID: self.id, terminalID: self.terminal.id, runtime: .terminal)
            }
            _ = try await scheduler.runNowReporting(job.id)
        }

        /// The launch typed into the pane, as every real one is marked. The
        /// agent's first hook says it is up.
        func launch() {
            appState.noteAgentLaunch(sessionID: id)
            if launchWorks { announce() } else { launched(ago: -3600) }
        }

        /// When the pending launch was typed. In the future it stays inside
        /// `AgentReadiness.hooklessLaunchGrace`, however slow the machine is.
        func launched(ago: TimeInterval) {
            appState.hookState(for: id).agentLaunchedAt = Date().addingTimeInterval(-ago)
        }

        func announce() {
            appState.hookState(for: id).noteHookEventForReadiness("SessionStart", at: Date().addingTimeInterval(-60))
        }

        var session: Session { appState.sessions.first { $0.id == id }! }

        func edit(_ change: (inout Session) -> Void) {
            change(&appState.sessions[appState.sessions.firstIndex { $0.id == id }!])
            let session = session
            service.store.mutate { data in data.sessions = [session] }
        }

        func hold() { edit { $0.snoozedUntil = SessionSnooze.indefiniteUntil } }
        func letGo() {
            edit {
                $0.snoozedUntil = nil
                $0.snoozeHoldEndedAt = Date()
            }
        }

        func agentFinished() { appState.hookState(for: id).activityState = .done }

        /// Tick until `done`, as crowd's loop does.
        func tick(until done: () -> Bool) async -> Bool {
            for _ in 0..<500 {
                scheduler.tick()
                if done() { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return done()
        }

        /// Several gaps go by.
        func wait() async {
            for _ in 0..<10 {
                scheduler.tick()
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    @Test("A run sends its prompts in order, once each, and completes after the last")
    func sendsInOrder() async throws {
        let crow = Crow()
        try await crow.run()
        crow.agentFinished()
        #expect(await crow.tick { crow.session.status == .completed })
        #expect(crow.sent == ["two\n", "three\n"])
        #expect(crow.session.jobPromptsToSend == nil)
    }

    @Test("A held run sends nothing and isn't completed, and goes on when the snooze ends")
    func waitsWhileHeld() async throws {
        let crow = Crow()
        try await crow.run(held: true)
        crow.agentFinished()
        await crow.wait()
        #expect(crow.sent.isEmpty)
        #expect(crow.session.status == .active)
        crow.letGo()
        #expect(await crow.tick { crow.session.status == .completed })
        #expect(crow.sent == ["two\n", "three\n"])
    }

    @Test("Finishing a held run drops its prompts, and reopening it sends none", arguments: [
        SessionStatus.completed, .archived,
    ])
    func finishedSendsNothing(status: SessionStatus) async throws {
        let crow = Crow()
        try await crow.run(held: true)
        await crow.wait()
        if status == .completed { crow.service.completeSession(id: crow.id) } else { crow.edit { $0.status = status } }
        await crow.wait()
        #expect(crow.sent.isEmpty)
        #expect(crow.session.status == status)
        #expect(crow.session.jobPromptsToSend == nil)
        crow.edit {
            $0.status = .active
            $0.snoozedUntil = nil
        }
        await crow.wait()
        #expect(crow.sent.isEmpty)
    }

    @Test("Finishing a run between two prompts sends no more")
    func finishedInTheGap() async throws {
        let crow = Crow()
        // On the main queue: after the scheduler set up the next prompt's gap,
        // and before that gap ends.
        crow.onSend = { [unowned crow] in
            DispatchQueue.main.async { crow.service.completeSession(id: crow.id) }
        }
        try await crow.run()
        #expect(await crow.tick { crow.session.status == .completed })
        await crow.wait()
        #expect(crow.sent == ["two\n"])
    }

    @Test("A restart while a run is held keeps its prompts, and it completes only after the last")
    func survivesARestartWhileHeld() async throws {
        let crow = Crow()
        crow.onSend = { [unowned crow] in crow.hold() }
        try await crow.run()
        #expect(await crow.tick { !crow.sent.isEmpty })
        crow.onSend = {}
        crow.boot()
        crow.agentFinished()
        await crow.wait()
        #expect(crow.sent == ["two\n"])
        #expect(crow.session.status == .active)
        crow.letGo()
        #expect(await crow.tick { crow.session.status == .completed })
        #expect(crow.sent == ["two\n", "three\n"])
    }

    @Test("A restart in the middle of a run that isn't held goes on with it, too")
    func survivesARestart() async throws {
        let crow = Crow()
        crow.scheduler.promptGap = 60
        try await crow.run()
        crow.boot()
        crow.agentFinished()
        #expect(await crow.tick { crow.session.status == .completed })
        #expect(crow.sent == ["two\n", "three\n"])
    }

    @Test("Prompts wait for an agent that exited: a shell would run them")
    func waitsForTheAgent() async throws {
        let crow = Crow()
        crow.pane = "zsh"
        try await crow.run()
        crow.agentFinished()
        await crow.wait()
        #expect(crow.sent.isEmpty)
        #expect(crow.session.status == .active)
        crow.pane = "claude"
        #expect(await crow.tick { crow.session.status == .completed })
        #expect(crow.sent == ["two\n", "three\n"])
    }

    /// A reboot, or a lost tmux server: Crow relaunches the agent, and its
    /// last turn is restored as done.
    @Test("Prompts wait while a relaunch is pending: at a shell, and until the agent is up", arguments: [true, false])
    func waitsForAPendingLaunch(hasHooks: Bool) async throws {
        let crow = Crow()
        try await crow.run(held: true)
        crow.letGo()
        crow.boot()
        crow.agentFinished()
        crow.pane = "zsh"
        crow.launchWorks = false
        crow.launch()
        await crow.wait()
        // However long the shell has been there.
        crow.launched(ago: 3600)
        await crow.wait()
        #expect(crow.sent.isEmpty)
        #expect(crow.session.jobPromptsToSend == ["two", "three"])
        #expect(crow.session.status == .active)
        // It has the pane, and hasn't drawn its prompt yet.
        crow.launched(ago: -3600)
        crow.pane = "claude"
        await crow.wait()
        #expect(crow.sent.isEmpty)
        // Its first hook, or the grace for an agent that sends none.
        if hasHooks { crow.announce() } else { crow.launched(ago: 3600) }
        #expect(await crow.tick { crow.session.status == .completed })
        #expect(crow.sent == ["two\n", "three\n"])
    }

    @Test("Prompts wait at an approval, at a usage limit, and while tmux can't name the pane")
    func waitsWhileTheAgentCantTakeOne() async throws {
        let crow = Crow()
        crow.pane = nil
        try await crow.run()
        crow.agentFinished()
        await crow.wait()
        #expect(crow.sent.isEmpty)
        crow.appState.hookState(for: crow.id).activityState = .waiting
        crow.pane = "claude"
        await crow.wait()
        #expect(crow.sent.isEmpty)
        crow.agentFinished()
        crow.appState.hookState(for: crow.id).usageLimit = AgentUsageLimit(detectedAt: Date(), source: .transcript)
        await crow.wait()
        #expect(crow.sent.isEmpty)
        #expect(crow.session.jobPromptsToSend == ["two", "three"])
        crow.appState.hookState(for: crow.id).usageLimit = nil
        #expect(await crow.tick { crow.session.status == .completed })
        #expect(crow.sent == ["two\n", "three\n"])
    }

    @Test("A prompt tmux refused is kept and sent again")
    func refusedPasteIsKept() async throws {
        let crow = Crow()
        crow.refusals = 2
        try await crow.run()
        crow.agentFinished()
        #expect(await crow.tick { crow.session.status == .completed })
        #expect(crow.refusals == 0)
        #expect(crow.sent == ["two\n", "three\n"])
    }

    @Test("Twelve hours after its start, or after its hold ended, a run sends nothing more and stays open")
    func outOfTime() async throws {
        let crow = Crow()
        crow.createdAt = Date().addingTimeInterval(-13 * 3600)
        try await crow.run()
        crow.agentFinished()
        await crow.wait()
        #expect(crow.sent.isEmpty)
        #expect(crow.session.status == .active)
        crow.letGo()
        #expect(await crow.tick { crow.session.status == .completed })
        #expect(crow.sent == ["two\n", "three\n"])
    }

    @Test("A single-prompt run has nothing left to send")
    func singlePrompt() async throws {
        let crow = Crow()
        try await crow.run(["one", " "])
        crow.agentFinished()
        #expect(crow.session.jobPromptsToSend == nil)
        #expect(await crow.tick { crow.session.status == .completed })
        #expect(crow.sent.isEmpty)
    }
}
