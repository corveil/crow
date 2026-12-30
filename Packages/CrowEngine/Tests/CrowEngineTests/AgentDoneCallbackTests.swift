import CrowClaude
import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowEngine

/// `AppState.onAgentDone` (ADR 0054): once per finished turn, for a terminal
/// session from its hooks and for an SDK session from its status.
@Suite("Agent done callback")
@MainActor
struct AgentDoneCallbackTests {
    final class Heard { var calls: [(UUID, String?)] = [] }

    @Test("a terminal session's Stop carries its reply; nothing else calls")
    func terminal() async {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-done-\(UUID().uuidString)")
        let appState = AppState(), store = JSONStore(directory: dir), heard = Heard()
        let session = Session(name: "a"), sdk = Session(name: "b", agentRuntime: .sdk)
        appState.sessions = [session, sdk]
        appState.onAgentDone = { heard.calls.append(($0, $1)) }
        let router = makeEngineRouter(EngineContext(
            appState: appState, store: store,
            sessionService: SessionService(store: store, appState: appState, hostBridge: NoopHostBridge()),
            issueTracker: nil, telemetryPort: nil, devRoot: dir.path, hostBridge: NoopHostBridge(),
            loadConfig: { nil }, applyConfig: { _ in nil }))
        func hook(_ event: String, _ payload: [String: JSONValue] = [:], _ id: UUID) async -> JSONRPCResponse {
            await router.handle(request: JSONRPCRequest(id: 1, method: "hook-event", params: [
                "session_id": .string(id.uuidString), "event_name": .string(event), "payload": .object(payload),
            ]))
        }
        _ = await hook("SessionStart", ["source": .string("resume")], session.id)
        _ = await hook("UserPromptSubmit", [:], session.id)
        _ = await hook("StopFailure", ["last_assistant_message": .string("API Error")], session.id)
        #expect(heard.calls.isEmpty)
        _ = await hook("UserPromptSubmit", [:], session.id)
        let reply = await hook("Stop", ["last_assistant_message": .string("All done.")], session.id)
        #expect(heard.calls.map(\.0) == [session.id])
        #expect(heard.calls.map(\.1) == ["All done."])
        // What the hook prints back is all the agent could see of it.
        #expect(Set((reply.result ?? [:]).keys) == ["received", "session_id", "event_name"])
        // An SDK session's hooks don't drive its state.
        _ = await hook("Stop", ["last_assistant_message": .string("x")], sdk.id)
        #expect(heard.calls.count == 1)
    }

    @Test("an SDK session calls once its run stays ended, and not when its runner comes back")
    func sdk() {
        final class Phase { var value = RuntimeRunnerPhase.live }
        let phase = Phase(), heard = Heard()
        let w = RuntimeSessionStatusPublisherTests.world(runnerPhase: { _ in phase.value })
        w.appState.onAgentDone = { heard.calls.append(($0, $1)) }
        var state = AgentProjectionState(sessionID: w.session.id)
        RuntimeSessionStatusPublisherTests.project(
            w.session.id, [.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running))], into: &state)
        RuntimeSessionStatusPublisherTests.feed(w, state)
        RuntimeSessionStatusPublisherTests.project(w.session.id, [.turnCompleted(AgentRuntimeTurnCompleted(
            turnID: "turn:1", status: .completed, usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1),
            durationMs: 5))], into: &state)
        RuntimeSessionStatusPublisherTests.feed(w, state)
        #expect(heard.calls.isEmpty, "held: a queued message may start the next run")
        w.clock.advance(RuntimeSessionStatus.workingExitHold + 1)
        w.publisher.refresh(sessionID: w.session.id)
        w.publisher.refresh(sessionID: w.session.id)
        #expect(heard.calls.map(\.0) == [w.session.id])
        phase.value = .gone
        w.publisher.refresh(sessionID: w.session.id)
        phase.value = .live
        w.publisher.refresh(sessionID: w.session.id)
        #expect(heard.calls.count == 1)
    }
}
