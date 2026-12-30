import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// crow#1817 review round 2: crowd gives each session's agent its merge
/// mode's contract (the seed) when the mode first applies or changes, the
/// way auto-respond's prompts reach the agent, instead of leaving it to
/// whoever called `set-autonomy` or `new-session`.
@Suite("Merge-mode seeds reach the session's agent (crow#1817)")
@MainActor
struct AutonomySeedDeliveryTests {
    final class Pane: @unchecked Sendable {
        var command: String? = "claude"
        var delivered: [String] = []
    }

    struct Fixture {
        let h: SessionAutonomyEngineTests.Harness
        let pane: Pane
        let coordinator: AutoRespondCoordinator

        var tracker: IssueTracker { h.tracker }
        var session: Session { h.session }
        @MainActor var seeded: SessionAutonomy? { h.state.sessions.first { $0.id == h.session.id }?.mergeSettingSeeded }
        @MainActor var storedSeeded: SessionAutonomy? {
            h.tracker.store.data.sessions.first { $0.id == h.session.id }?.mergeSettingSeeded
        }

        @MainActor func setMode(_ mode: SessionAutonomy?) {
            guard let idx = h.state.sessions.firstIndex(where: { $0.id == h.session.id }) else { return }
            h.state.sessions[idx].mergeSetting = mode.map { .chosen($0) }
        }

        @MainActor func addTerminal() {
            let terminal = SessionTerminal(sessionID: h.session.id, name: "Claude", cwd: "/work", isManaged: true)
            h.state.terminals[h.session.id] = [terminal]
            h.state.terminalReadiness[terminal.id] = .agentLaunched
        }
    }

    /// A work session with a PR link and, unless `withTerminal` is false, an
    /// agent terminal. The tracker's seed hook goes to the coordinator, and a
    /// held seed that reaches the agent is marked given, as crowd wires them.
    func fixture(
        setting: SessionAutonomy? = nil, ticket: Bool = false, kind: SessionKind = .work,
        withTerminal: Bool = true
    ) -> Fixture {
        let h = SessionAutonomyEngineTests.harness(setting: setting, ticket: ticket)
        if kind != .work, let idx = h.state.sessions.firstIndex(where: { $0.id == h.session.id }) {
            h.state.sessions[idx].kind = kind
        }
        h.tracker.store.mutate { $0.sessions = h.state.sessions }
        let pane = Pane()
        let coordinator = AutoRespondCoordinator(
            appState: h.state, providerManager: ProviderManager(),
            settingsProvider: { AutoRespondSettings() },
            delivery: .init(
                canSend: { _ in true },
                deliver: { _, text in pane.delivered.append(text) },
                paneCommand: { _ in pane.command }))
        h.tracker.onAutonomySeed = { coordinator.dispatchAutonomySeed(sessionID: $0, mode: $1) }
        let prefix = QuickActionPrompts.autonomySeedPromptKeyPrefix
        coordinator.onPromptDelivered = { [weak tracker = h.tracker] id, key in
            guard key.hasPrefix(prefix), let mode = SessionAutonomy(rawValue: String(key.dropFirst(prefix.count)))
            else { return }
            tracker?.markAutonomySeeded(sessionID: id, mode: mode)
        }
        let f = Fixture(h: h, pane: pane, coordinator: coordinator)
        if withTerminal { f.addTerminal() }
        return f
    }

    /// The reviewer's case: a ticketless session, which starts as Ask me, and nobody passing anything on.
    @Test func aDefaultAskMeSessionHearsAboutMarkWIPOnce() {
        let f = fixture()
        f.tracker.deliverAutonomySeeds()
        #expect(f.pane.delivered.count == 1)
        let message = f.pane.delivered.first ?? ""
        #expect(message.contains("**Ask me**"))
        #expect(message.contains("crow mark-wip"))
        #expect(message.hasSuffix("\n"), "submitted, not left in the prompt box")
        #expect(f.seeded == .ask)
        #expect(f.storedSeeded == .ask, "a restart doesn't send it again")

        f.tracker.deliverAutonomySeeds()
        #expect(f.pane.delivered.count == 1)
    }

    /// The web and `crow set-autonomy` change the stored setting; the next
    /// pass (or the handler's own call) gives the agent the new contract.
    @Test func aChangedSettingIsDeliveredAgain() {
        let f = fixture()
        f.tracker.deliverAutonomySeeds()
        f.setMode(.ship)
        #expect(f.tracker.deliverAutonomySeed(sessionID: f.session.id) == .sent)
        #expect(f.pane.delivered.count == 2)
        #expect(f.pane.delivered.last?.contains("**Ship**") == true)
        #expect(f.seeded == .ship)
        f.setMode(.hold)
        f.tracker.deliverAutonomySeeds()
        #expect(f.pane.delivered.count == 3)
        #expect(f.pane.delivered.last?.contains("**Hold**") == true)
    }

    @Test func aTicketedSessionNobodyChoseForGetsNoSeed() {
        for f in [fixture(ticket: true), fixture(kind: .review)] {
            f.tracker.deliverAutonomySeeds()
            #expect(f.pane.delivered.isEmpty)
            #expect(f.seeded == nil)
            #expect(f.tracker.deliverAutonomySeed(sessionID: f.session.id) == nil)
        }
    }

    /// A session created before its agent is up: nothing is marked, and the
    /// first pass after the terminal appears delivers it.
    @Test func aSessionWithNoAgentYetIsAskedAgainLater() {
        let f = fixture(withTerminal: false)
        f.tracker.deliverAutonomySeeds()
        #expect(f.seeded == nil)
        f.addTerminal()
        f.tracker.deliverAutonomySeeds()
        #expect(f.pane.delivered.count == 1)
        #expect(f.seeded == .ask)
    }

    /// An agent that exited to a shell: the seed waits, isn't held twice,
    /// and is marked given once it reaches the relaunched agent.
    @Test func aHeldSeedIsMarkedGivenWhenItReachesTheAgent() {
        let f = fixture()
        f.pane.command = "zsh"
        f.tracker.deliverAutonomySeeds()
        f.tracker.deliverAutonomySeeds()
        #expect(f.pane.delivered.isEmpty)
        #expect(f.coordinator.held[f.session.id]?.map(\.key) == ["autonomy-seed|ask"])
        #expect(f.seeded == nil)

        f.pane.command = "claude"
        #expect(f.coordinator.releaseNextHeld(sessionID: f.session.id))
        #expect(f.pane.delivered.count == 1)
        #expect(f.seeded == .ask)
        #expect(f.storedSeeded == .ask)
    }

    @Test func managersAndReviewSessionsAreRefused() {
        let f = fixture(kind: .review)
        #expect(f.coordinator.dispatchAutonomySeed(sessionID: f.session.id, mode: .ask) == .forbiddenOnReviewSession)
        #expect(f.pane.delivered.isEmpty)
        // A Manager with a PR has a setting and hears nothing about it (crow#2089).
        let manager = fixture(kind: .manager)
        #expect(manager.tracker.autonomy(for: manager.h.state.sessions[0])?.mode == .ask)
        manager.tracker.deliverAutonomySeeds()
        #expect(manager.tracker.deliverAutonomySeed(sessionID: manager.session.id) == nil)
        #expect(manager.pane.delivered.isEmpty && manager.coordinator.held.isEmpty)
    }
}
