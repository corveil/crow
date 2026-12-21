import Foundation
import Testing
import CrowCore
import CrowClaude
import CrowIPC
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// crow#1827: settling a session (done for now) and auto-settle, behind the
/// `threads.settle` trial flag.
@Suite("Settled sessions (crow#1827)")
@MainActor
struct SessionSettlementTests {

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let week = SessionSettlement.autoSettleIdle

    // MARK: - Fixtures

    private func session(
        status: SessionStatus = .active, kind: SessionKind = .work, runtime: AgentRuntime = .terminal,
        createdAt: Date? = nil
    ) -> Session {
        Session(
            name: "s", status: status, kind: kind, agentRuntime: runtime,
            createdAt: createdAt ?? now.addingTimeInterval(-30 * 24 * 3600),
            updatedAt: createdAt ?? now.addingTimeInterval(-30 * 24 * 3600))
    }

    private func idle(_ session: Session, for seconds: TimeInterval) -> SessionSettlement.Inputs {
        SessionSettlement.Inputs(session: session, lastActiveAt: now.addingTimeInterval(-seconds))
    }

    private func flagOn() -> AppConfig {
        var config = AppConfig()
        config.experiments[ExperimentSpec.threadsSettle.key] = ExperimentState(enabled: true)
        return config
    }

    private func tempStore() throws -> (JSONStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("crow-1827-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (JSONStore(directory: root), root)
    }

    private func makeRouter(
        _ appState: AppState, _ store: JSONStore, root: URL, config: AppConfig?
    ) -> CommandRouter {
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        return makeEngineRouter(EngineContext(
            appState: appState,
            store: store,
            sessionService: service,
            issueTracker: nil,
            telemetryPort: nil,
            devRoot: root.path,
            hostBridge: NoopHostBridge(),
            loadConfig: { config.map { (root.path, $0) } },
            applyConfig: { _ in nil }
        ))
    }

    private func call(
        _ router: CommandRouter, _ method: String, _ params: [String: JSONValue]
    ) async -> JSONRPCResponse {
        await router.handle(request: JSONRPCRequest(id: 1, method: method, params: params))
    }

    private func prLink(_ id: UUID) -> SessionLink {
        SessionLink(sessionID: id, label: "PR #1", url: "https://github.com/foo/bar/pull/1", linkType: .pr)
    }

    // MARK: - Auto-settle: the 7-day boundary

    @Test func settlesAtExactlySevenIdleDays() {
        let s = session()
        #expect(SessionSettlement.autoSettleHold(idle(s, for: week), now: now) == nil)
        #expect(SessionSettlement.autoSettleHold(idle(s, for: week + 3600), now: now) == nil)
        #expect(SessionSettlement.decideAutoSettle([idle(s, for: week)], now: now) == [s.id])
    }

    @Test func aSecondShortOfSevenDaysIsRecentlyActive() {
        let s = session()
        #expect(SessionSettlement.autoSettleHold(idle(s, for: week - 1), now: now) == .recentlyActive)
        #expect(SessionSettlement.decideAutoSettle([idle(s, for: week - 1)], now: now).isEmpty)
    }

    @Test func lastActiveIsTheLatestOfCreationPromptRunEndAndUnsettle() {
        let created = now.addingTimeInterval(-30 * 24 * 3600)
        let recent = now.addingTimeInterval(-3600)
        #expect(SessionSettlement.lastActiveAt(createdAt: created, [nil, nil]) == created)
        #expect(SessionSettlement.lastActiveAt(createdAt: created, [nil, recent, created]) == recent)
        #expect(SessionSettlement.lastActiveAt(createdAt: recent, [created]) == recent)
    }

    // MARK: - Auto-settle: each guard

    @Test func everyGuardHoldsAnOtherwiseIdleSession() {
        let long = week * 2
        var paused = session(status: .paused)
        #expect(SessionSettlement.autoSettleHold(idle(paused, for: long), now: now) == nil, "paused settles")
        paused.status = .inReview
        #expect(SessionSettlement.autoSettleHold(idle(paused, for: long), now: now) == nil, "in review settles")

        for status in [SessionStatus.completed, .archived] {
            #expect(SessionSettlement.autoSettleHold(idle(session(status: status), for: long), now: now) == .notOpen)
        }

        var manager = session(kind: .manager)
        manager = Session(
            id: AppState.managerSessionID, name: "Manager", status: .active, kind: .manager,
            createdAt: manager.createdAt, updatedAt: manager.updatedAt)
        #expect(SessionSettlement.autoSettleHold(idle(manager, for: long), now: now) == .primaryManager)
        #expect(
            SessionSettlement.autoSettleHold(idle(session(kind: .manager), for: long), now: now) == nil,
            "an extra Manager settles like any session")

        #expect(SessionSettlement.autoSettleHold(idle(session(kind: .job), for: long), now: now) == .job)

        var settled = session()
        settled.settledAt = now.addingTimeInterval(-long)
        #expect(SessionSettlement.autoSettleHold(idle(settled, for: long), now: now) == .settled)

        var off = session()
        off.autoSettleDisabled = true
        #expect(SessionSettlement.autoSettleHold(idle(off, for: long), now: now) == .autoSettleOff)

        let s = session()
        let base = idle(s, for: long)
        var request = base
        request.requestOpen = true
        #expect(SessionSettlement.autoSettleHold(request, now: now) == .requestOpen)
        var working = base
        working.working = true
        #expect(SessionSettlement.autoSettleHold(working, now: now) == .working)
        var held = base
        held.promptHeld = true
        #expect(SessionSettlement.autoSettleHold(held, now: now) == .promptHeld)
        var pr = base
        pr.prOpen = true
        #expect(SessionSettlement.autoSettleHold(pr, now: now) == .prOpen)

        #expect(SessionSettlement.decideAutoSettle([request, working, held, pr, base], now: now) == [s.id])
    }

    // MARK: - Auto-settle: inputs from AppState

    @Test func inputsReadHookStateRuntimeStatusLinksAndQueue() {
        let appState = AppState()
        var terminal = session()
        terminal.unsettledAt = now.addingTimeInterval(-2 * 24 * 3600)
        appState.sessions = [terminal]

        var inputs = SessionSettlement.inputs(for: terminal, appState: appState, heldPrompts: [])
        #expect(inputs.lastActiveAt == terminal.unsettledAt, "unsettled_at restarts the 7 days")
        #expect(!inputs.requestOpen && !inputs.working && !inputs.promptHeld && !inputs.prOpen)

        let hook = appState.hookState(for: terminal.id)
        hook.lastPromptAt = now.addingTimeInterval(-3600)
        hook.pendingNotification = HookNotification(message: "Allow?", notificationType: "permission_prompt")
        hook.activityState = .working
        inputs = SessionSettlement.inputs(for: terminal, appState: appState, heldPrompts: [terminal.id])
        #expect(inputs.lastActiveAt == hook.lastPromptAt)
        #expect(inputs.requestOpen)
        #expect(inputs.working)
        #expect(inputs.promptHeld, "auto-respond holds a prompt for it")

        appState.links[terminal.id] = [prLink(terminal.id)]
        #expect(SessionSettlement.inputs(for: terminal, appState: appState, heldPrompts: []).prOpen,
                "a PR link with no status yet reads as open")
        appState.prStatus[terminal.id] = PRStatus(isOpen: false)
        #expect(!SessionSettlement.inputs(for: terminal, appState: appState, heldPrompts: []).prOpen)
        appState.prStatus[terminal.id] = PRStatus(isOpen: true)
        #expect(SessionSettlement.inputs(for: terminal, appState: appState, heldPrompts: []).prOpen)
    }

    @Test func sdkInputsReadTheRuntimeStatusAndQueue() {
        let appState = AppState()
        var sdk = session(runtime: .sdk)
        sdk.agentQueue = AgentMessageQueueState(entries: [
            AgentQueuedMessage(id: UUID(), text: "next", queuedAt: now),
        ])
        appState.sessions = [sdk]
        let ended = "2027-01-15T08:00:00.000Z"
        appState.hookState(for: sdk.id).runtimeStatus = RuntimeSessionStatus(
            runner: .live, activity: .idle, agentState: .idle,
            backgroundTasks: [AgentBackgroundTaskSummary(
                taskID: "t1", kind: .shell, description: "watch", startedAt: ended)],
            latestRunCompletedAt: ended)
        let inputs = SessionSettlement.inputs(for: sdk, appState: appState, heldPrompts: [])
        #expect(inputs.lastActiveAt == RuntimeSessionStatus.parseTimestamp(ended))
        #expect(inputs.working, "a live background task holds it")
        #expect(inputs.promptHeld, "a queued message holds it")
    }

    @Test func trackerPassSettlesOnlyWhileTheFlagIsOn() throws {
        let appState = AppState()
        let stale = session()
        let fresh = session(createdAt: now.addingTimeInterval(-3600))
        var held = session()
        held.name = "held"
        let sdkBeforePublishing = session(runtime: .sdk)
        appState.sessions = [stale, fresh, held, sdkBeforePublishing]
        let (store, _) = try tempStore()
        let tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: store)
        final class Settled { var ids: [UUID] = [] }
        let settled = Settled()
        tracker.onAutoSettle = { settled.ids.append($0) }
        tracker.heldPromptSessionsProvider = { [held.id] }

        tracker.completion.autoSettleIdleSessions(config: AppConfig(), now: now)
        #expect(settled.ids.isEmpty, "the trial off: nothing settles")

        tracker.completion.autoSettleIdleSessions(config: flagOn(), now: now)
        #expect(settled.ids == [stale.id], "an SDK session waits until crowd publishes its state")

        settled.ids = []
        appState.runtimeStatusPublishing = true
        tracker.completion.autoSettleIdleSessions(config: flagOn(), now: now)
        #expect(settled.ids == [stale.id, sdkBeforePublishing.id])
    }

    // MARK: - Cleanup never reads settled

    @Test func cleanupNeverDeletesASessionForBeingSettled() {
        let longAgo = now.addingTimeInterval(-30 * 24 * 3600)
        var open = [SessionStatus.active, .paused, .inReview].map { status -> Session in
            var s = session(status: status, createdAt: longAgo)
            s.settledAt = longAgo
            return s
        }
        #expect(IssueTracker.sessionsEligibleForCleanup(sessions: open, retentionHours: 24, now: now).isEmpty)

        var archived = session(status: .archived, createdAt: longAgo)
        archived.settledAt = longAgo
        open.append(archived)
        #expect(IssueTracker.sessionsEligibleForCleanup(sessions: open, retentionHours: 24, now: now)
            == [archived.id], "archiving a settled session is like any archive")
    }

    // MARK: - SessionService

    @Test func settleUnsettleAndOptOutPersistWithoutTouchingUpdatedAt() throws {
        let (store, _) = try tempStore()
        let appState = AppState()
        let s = session()
        appState.sessions = [s]
        store.mutate { $0.sessions = [s] }
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())

        #expect(service.settleSession(id: s.id, at: now, why: "test"))
        #expect(!service.settleSession(id: s.id, at: now.addingTimeInterval(60), why: "again"),
                "settled already: its settled_at stands")
        #expect(appState.sessions[0].settledAt == now)
        #expect(store.data.sessions[0].settledAt == now)
        #expect(appState.sessions[0].updatedAt == s.updatedAt)
        #expect(appState.sessions[0].status == .active)

        let back = now.addingTimeInterval(120)
        #expect(service.unsettleSession(id: s.id, at: back, why: "test"))
        #expect(!service.unsettleSession(id: s.id, at: back, why: "again"), "not settled: nothing written")
        #expect(appState.sessions[0].settledAt == nil)
        #expect(appState.sessions[0].unsettledAt == back)
        #expect(store.data.sessions[0].settledAt == nil)
        #expect(store.data.sessions[0].unsettledAt == back)

        service.setAutoSettle(id: s.id, enabled: false)
        #expect(appState.sessions[0].autoSettleDisabled)
        #expect(store.data.sessions[0].autoSettleDisabled)
        service.setAutoSettle(id: s.id, enabled: true)
        #expect(!store.data.sessions[0].autoSettleDisabled)
    }

    @Test func aTurnOrAPendingRequestFromTheRuntimeUnsettles() throws {
        let (store, _) = try tempStore()
        let appState = AppState()
        var s = session(runtime: .sdk)
        s.settledAt = now
        appState.sessions = [s]
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        func event(_ body: AgentRuntimeEventBody) -> AgentRuntimeEvent {
            AgentRuntimeEvent(sessionID: s.id, at: "2027-01-15T08:00:00.000Z", body: body)
        }
        let resolved = AgentRuntimeRequest(
            requestID: "r0", turnID: "t0", kind: .command, status: .resolved,
            responseCapability: .live(supportsFeedback: true), createdAt: "2027-01-15T08:00:00Z", toolName: "Bash")
        #expect(!service.unsettleOnRuntimeEvents(sessionID: s.id, events: [event(.requestOpened(resolved))]),
                "a request that isn't pending doesn't bring it back")
        #expect(appState.sessions[0].settledAt == now)

        #expect(service.unsettleOnRuntimeEvents(sessionID: s.id, events: [
            event(.turnStarted(AgentRuntimeTurnStarted(turnID: "t1", status: .running))),
        ]))
        #expect(appState.sessions[0].settledAt == nil)
        #expect(appState.sessions[0].unsettledAt != nil)

        appState.sessions[0].settledAt = now
        let pending = AgentRuntimeRequest(
            requestID: "r1", turnID: "t1", kind: .userInput, status: .pending,
            responseCapability: .live(supportsFeedback: false), createdAt: "2027-01-15T08:00:00Z",
            toolName: "AskUserQuestion")
        #expect(service.unsettleOnRuntimeEvents(sessionID: s.id, events: [event(.requestOpened(pending))]))
        #expect(appState.sessions[0].settledAt == nil)
    }

    @Test func committedBatchesFromTheEventStoreUnsettle() async throws {
        let (store, _) = try tempStore()
        let appState = AppState()
        var s = session(runtime: .sdk)
        s.settledAt = now
        appState.sessions = [s]
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let events = try AgentEventStore.inMemory()
        let follower = Task.detached { await SessionSettlement.follow(events, service: service) }
        // The follower subscribes when it first runs: a batch committed
        // before then isn't seen, so try until one lands.
        for attempt in 1...100 where appState.sessions[0].settledAt != nil {
            try await events.append(session: s.id, events: [AgentEventInput(
                eventID: "e\(attempt)",
                event: AgentRuntimeEvent(
                    sessionID: s.id, at: "2027-01-15T08:00:00.000Z",
                    body: .turnStarted(AgentRuntimeTurnStarted(turnID: "t\(attempt)", status: .running))))])
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(appState.sessions[0].settledAt == nil)
        await events.close()
        await follower.value
    }

    // MARK: - Hooks unsettle

    @Test func aPromptOrAnApprovalFromHooksUnsettles() async throws {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let (store, root) = try tempStore()
        let appState = AppState()
        var s = Session(name: "terminal", agentKind: .claudeCode)
        s.settledAt = now
        appState.sessions = [s]
        let router = makeRouter(appState, store, root: root, config: flagOn())

        var response = await call(router, "hook-event", [
            "session_id": .string(s.id.uuidString),
            "event_name": .string("UserPromptSubmit"),
            "payload": .object([:]),
        ])
        #expect(response.error == nil)
        #expect(appState.sessions[0].settledAt == nil, "a new turn brings it back")
        #expect(appState.sessions[0].unsettledAt != nil)

        // Finish the turn, settle again, then an approval opens.
        _ = await call(router, "hook-event", [
            "session_id": .string(s.id.uuidString), "event_name": .string("Stop"), "payload": .object([:]),
        ])
        appState.sessions[0].settledAt = now
        response = await call(router, "hook-event", [
            "session_id": .string(s.id.uuidString),
            "event_name": .string("Notification"),
            "payload": .object([
                "message": .string("Claude needs your permission to use Bash"),
                "notification_type": .string("permission_prompt"),
            ]),
        ])
        #expect(response.error == nil)
        #expect(appState.hookState(for: s.id).pendingNotification != nil)
        #expect(appState.sessions[0].settledAt == nil, "an approval brings it back")
    }

    // MARK: - RPCs

    @Test func settleSessionIsRefusedWhileTheTrialIsOff() async throws {
        let (store, root) = try tempStore()
        let appState = AppState()
        let s = session()
        appState.sessions = [s]
        let router = makeRouter(appState, store, root: root, config: AppConfig())
        let response = await call(router, "settle-session", ["session_id": .string(s.id.uuidString)])
        #expect(response.error?.message.contains("crow flag on threads.settle") == true)
        #expect(appState.sessions[0].settledAt == nil)
    }

    @Test func settleSessionSettlesAndReportsItsFields() async throws {
        let (store, root) = try tempStore()
        let appState = AppState()
        let s = session()
        appState.sessions = [s]
        store.mutate { $0.sessions = [s] }
        let router = makeRouter(appState, store, root: root, config: flagOn())

        var response = await call(router, "settle-session", ["session_id": .string(s.id.uuidString)])
        #expect(response.error == nil)
        #expect(response.result?["ok"] == .bool(true))
        #expect(response.result?["already_settled"] == .bool(false))
        #expect(response.result?["settled_at"]?.stringValue != nil)
        #expect(response.result?["auto_settle"] == .bool(true))
        #expect(store.data.sessions[0].settledAt != nil)

        response = await call(router, "settle-session", ["session_id": .string(s.id.uuidString)])
        #expect(response.result?["already_settled"] == .bool(true))

        response = await call(router, "get-session", ["session_id": .string(s.id.uuidString)])
        #expect(response.result?["settled_at"]?.stringValue != nil)
        #expect(response.result?["unsettled_at"] == .null)
        #expect(response.result?["auto_settle"] == .bool(true))

        response = await call(router, "unsettle-session", ["session_id": .string(s.id.uuidString)])
        #expect(response.result?["was_settled"] == .bool(true))
        #expect(response.result?["settled_at"] == .null)
        #expect(response.result?["unsettled_at"]?.stringValue != nil)
        response = await call(router, "unsettle-session", ["session_id": .string(s.id.uuidString)])
        #expect(response.result?["was_settled"] == .bool(false))
    }

    @Test func settleSessionRefusesWhatCantBeSettled() async throws {
        let (store, root) = try tempStore()
        let appState = AppState()
        let manager = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager)
        let job = session(kind: .job)
        let completed = session(status: .completed)
        let waiting = session()
        appState.sessions = [manager, job, completed, waiting]
        appState.hookState(for: waiting.id).pendingNotification =
            HookNotification(message: "Allow?", notificationType: "permission_prompt")
        let router = makeRouter(appState, store, root: root, config: flagOn())

        for (s, phrase) in [(manager, "primary Manager"), (job, "job"), (completed, "completed"), (waiting, "waiting on you")] {
            let response = await call(router, "settle-session", ["session_id": .string(s.id.uuidString)])
            #expect(response.error?.message.contains(phrase) == true, "\(phrase)")
        }
        #expect(appState.sessions.allSatisfy { $0.settledAt == nil })

        let missing = await call(router, "settle-session", ["session_id": .string(UUID().uuidString)])
        #expect(missing.error?.message.contains("not found") == true)
        let bad = await call(router, "settle-session", ["session_id": .string("nope")])
        #expect(bad.error != nil)
    }

    @Test func setAutoSettleStoresTheOptOutAndWarnsWhileTheTrialIsOff() async throws {
        let (store, root) = try tempStore()
        let appState = AppState()
        let s = session()
        appState.sessions = [s]
        store.mutate { $0.sessions = [s] }

        var router = makeRouter(appState, store, root: root, config: AppConfig())
        var response = await call(router, "set-auto-settle", [
            "session_id": .string(s.id.uuidString), "enabled": .bool(false),
        ])
        #expect(response.error == nil)
        #expect(response.result?["auto_settle"] == .bool(false))
        #expect(response.result?["warning"]?.stringValue?.contains("threads.settle") == true)
        #expect(store.data.sessions[0].autoSettleDisabled)

        router = makeRouter(appState, store, root: root, config: flagOn())
        response = await call(router, "set-auto-settle", [
            "session_id": .string(s.id.uuidString), "enabled": .bool(true),
        ])
        #expect(response.result?["auto_settle"] == .bool(true))
        #expect(response.result?["warning"] == nil)

        response = await call(router, "set-auto-settle", ["session_id": .string(s.id.uuidString)])
        #expect(response.error != nil, "enabled is required")

        appState.sessions.append(Session(id: AppState.managerSessionID, name: "Manager", kind: .manager))
        response = await call(router, "set-auto-settle", [
            "session_id": .string(AppState.managerSessionID.uuidString), "enabled": .bool(false),
        ])
        #expect(response.error?.message.contains("primary Manager") == true)
    }
}
