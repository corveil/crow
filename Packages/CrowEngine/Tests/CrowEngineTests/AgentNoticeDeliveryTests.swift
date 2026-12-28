import CrowCore
import CrowProvider
import Foundation
import Testing
@testable import CrowEngine

/// ``AutoRespondCoordinator/notifyAgent(sessionID:key:text:)`` (crow#1833):
/// the merge notice's path, shared with a child's worktree takeover. It says
/// whether the notice went, is held for an SDK agent that gets it once it can
/// take a message, or never reaches the agent, so callers tell the operator
/// the truth about each.
@Suite("Agent notices: sent, queued or not sent (crow#1833)")
@MainActor
struct AgentNoticeDeliveryTests {
    final class Pane: @unchecked Sendable {
        var delivered: [String] = []
        var command: String? = "claude"
    }

    private func coordinator(
        route: AgentInputRoute?, hold: AgentInputHold? = nil, pane: Pane = Pane()
    ) -> (AutoRespondCoordinator, UUID) {
        let appState = AppState()
        let session = Session(name: "work", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        let terminal = SessionTerminal(sessionID: session.id, name: "Claude", cwd: "/work", isManaged: true)
        appState.terminals[session.id] = [terminal]
        var routeFor: (@MainActor (UUID) -> AgentInputRoute)?
        if let route { routeFor = { _ in route } }
        let delivery = AutoRespondCoordinator.Delivery(
            canSend: { _ in true },
            deliver: { _, text in pane.delivered.append(text) },
            paneCommand: { _ in pane.command },
            route: routeFor,
            runtimeHold: { _ in hold },
            sendToRuntime: { _, _, _, _ in })
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(),
            settingsProvider: { AutoRespondSettings() }, delivery: delivery)
        return (coordinator, session.id)
    }

    @Test func aRunningTerminalAgentGetsItNow() {
        let pane = Pane()
        let (coordinator, id) = coordinator(route: nil, pane: pane)
        #expect(coordinator.notifyAgent(sessionID: id, key: "k", text: "hello\n") == .sent)
        #expect(pane.delivered == ["hello\n"])
    }

    @Test func aShellInThePaneGetsNothing() {
        let pane = Pane()
        pane.command = "zsh"
        let (coordinator, id) = coordinator(route: nil, pane: pane)
        #expect(coordinator.notifyAgent(sessionID: id, key: "k", text: "hello\n") == .notSent)
        #expect(pane.delivered.isEmpty)
    }

    @Test func noWayInIsNotSent() {
        let (coordinator, id) = coordinator(route: .unavailable("no managed terminal"))
        #expect(coordinator.notifyAgent(sessionID: id, key: "k", text: "hello\n") == .notSent)
    }

    @Test func anSDKAgentThatCanTakeAMessageIsSent() {
        let (coordinator, id) = coordinator(route: .runtime, hold: nil)
        #expect(coordinator.notifyAgent(sessionID: id, key: "k", text: "hello\n") == .sent)
    }

    @Test(arguments: [AgentInputHold.runnerDetached, .requestPending, .usageLimit])
    func anSDKAgentThatCantYetIsQueuedNotLost(hold: AgentInputHold) {
        let (coordinator, id) = coordinator(route: .runtime, hold: hold)
        #expect(coordinator.notifyAgent(sessionID: id, key: "k", text: "hello\n") == .queued)
        #expect(coordinator.held[id]?.map(\.key) == ["k"])
    }
}
