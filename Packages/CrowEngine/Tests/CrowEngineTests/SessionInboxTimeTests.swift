import Foundation
import Testing
import CrowCore
import CrowIPC
@testable import CrowEngine

/// `inbox_at` (crow#1819): the latest of a session's creation, its last
/// prompt, its latest run's end and the request it waits on, for terminal and
/// SDK sessions alike.
@Suite("inbox_at (crow#1819)")
@MainActor
struct SessionInboxTimeTests {
    let created = Date(timeIntervalSince1970: 1_797_000_000)  // 2026-12-11T14:40:00Z
    func t(_ seconds: TimeInterval) -> Date { created.addingTimeInterval(seconds) }
    func iso(_ seconds: TimeInterval) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt.string(from: t(seconds))
    }

    @Test func theLatestOfCreatedAndEveryDateGiven() {
        #expect(SessionInboxTime.latest(createdAt: created, []) == created)
        #expect(SessionInboxTime.latest(createdAt: created, [nil, nil]) == created)
        #expect(SessionInboxTime.latest(createdAt: created, [t(5), nil, t(30), t(10)]) == t(30))
        // A date before creation (a clock set back) never moves it earlier.
        #expect(SessionInboxTime.latest(createdAt: created, [t(-60)]) == created)
    }

    @Test func aSessionWithNoHookStateCountsFromItsCreation() {
        let appState = AppState()
        let session = Session(name: "new", createdAt: created)
        appState.sessions = [session]
        #expect(SessionInboxTime.inboxAt(for: session, appState: appState) == created)
    }

    @Test func aTerminalSessionReadsItsPromptTurnEndAndAttention() {
        let appState = AppState()
        let session = Session(name: "term", createdAt: created)
        appState.sessions = [session]
        let hook = appState.hookState(for: session.id)

        hook.lastPromptAt = t(10)
        #expect(SessionInboxTime.inboxAt(for: session, appState: appState) == t(10), "a prompt sent")

        hook.lastTopLevelStopAt = t(40)
        #expect(SessionInboxTime.inboxAt(for: session, appState: appState) == t(40), "the turn ended")

        hook.pendingNotification = HookNotification(
            message: "Claude needs your permission", notificationType: "permission_prompt", timestamp: t(70))
        #expect(SessionInboxTime.inboxAt(for: session, appState: appState) == t(70), "a permission prompt opened")

        // After a crowd restart the prompt time is gone; the persisted turn
        // end still counts.
        hook.lastPromptAt = nil
        hook.pendingNotification = nil
        #expect(SessionInboxTime.inboxAt(for: session, appState: appState) == t(40))
    }

    @Test func anSDKSessionReadsItsRuntimeStatus() {
        let appState = AppState()
        let session = Session(name: "sdk", agentRuntime: .sdk, createdAt: created)
        appState.sessions = [session]
        let hook = appState.hookState(for: session.id)

        hook.runtimeStatus = RuntimeSessionStatus(
            runner: .live, activity: .working, agentState: .working, workingSince: iso(20))
        #expect(SessionInboxTime.inboxAt(for: session, appState: appState) == t(20), "a run started")

        hook.runtimeStatus = RuntimeSessionStatus(
            runner: .live, activity: .done, agentState: .idle, latestRunCompletedAt: iso(50))
        #expect(SessionInboxTime.inboxAt(for: session, appState: appState) == t(50), "the run ended")

        let request = AgentRuntimeRequest(
            requestID: "request:1", turnID: "turn:1", kind: .command, status: .pending,
            responseCapability: .live(supportsFeedback: true), createdAt: iso(80), toolName: "ExitPlanMode")
        hook.runtimeStatus = RuntimeSessionStatus(
            runner: .gone, activity: .idle, agentState: .exited, pendingRequest: request,
            latestRunCompletedAt: iso(50))
        #expect(SessionInboxTime.inboxAt(for: session, appState: appState) == t(80),
                "a request opened, even with no runner to take the answer")

        hook.runtimeStatus = RuntimeSessionStatus(
            runner: .live, activity: .waiting, attention: .question, attentionSince: t(90),
            agentState: .waitingPermission, latestRunCompletedAt: iso(50))
        #expect(SessionInboxTime.inboxAt(for: session, appState: appState) == t(90), "a question opened")
    }

    @Test func aRuntimeStatusLeftOnATerminalSessionIsIgnored() {
        let appState = AppState()
        let session = Session(name: "fell back", agentRuntime: .terminal, createdAt: created)
        appState.sessions = [session]
        appState.hookState(for: session.id).runtimeStatus = RuntimeSessionStatus(
            runner: .gone, activity: .idle, agentState: .exited, latestRunCompletedAt: iso(500))
        #expect(SessionInboxTime.inboxAt(for: session, appState: appState) == created)
    }

    @Test func theFieldIsISOWithMilliseconds() throws {
        let value = SessionInboxTime.field(t(1.25))
        let text = try #require(value.stringValue)
        #expect(text == "2026-12-11T14:40:01.250Z")
        #expect(RuntimeSessionStatus.parseTimestamp(text) == t(1.25))
    }
}
