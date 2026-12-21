import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import CrowProvider
import Foundation
import Testing
@testable import CrowDaemon

/// `set-autonomy` (crow#1817): a session may set its own mode only to
/// full-stop. Loosening it is the operator's call (the session menu, or a
/// Manager). The CLI names its `$CROW_SESSION_ID` as `from_session`. A
/// changed mode's contract goes to the session's agent from crowd itself.
@Suite("set-autonomy: the self-change guard and seed delivery (crow#1817)")
@MainActor
struct AutonomyRPCHandlerTests {
    struct Fixture {
        let appState: AppState
        let session: Session
        let handlers: [String: CommandRouter.Handler]

        func setAutonomy(_ mode: String?, from caller: UUID?) async throws -> [String: JSONValue] {
            var params: [String: JSONValue] = [
                "session_id": .string(session.id.uuidString),
                "autonomy": mode.map { .string($0) } ?? .null,
            ]
            if let caller { params["from_session"] = .string(caller.uuidString) }
            return try await handlers["set-autonomy"]!(params)
        }

        @MainActor var stored: SessionAutonomy? { appState.sessions.first { $0.id == session.id }?.autonomy }
        @MainActor var seeded: SessionAutonomy? { appState.sessions.first { $0.id == session.id }?.autonomySeeded }
    }

    /// With `seed`, the flag is on and the daemon has a tracker whose seed
    /// hook answers `seed` and records each mode it was asked to send.
    func fixture(
        autonomy: SessionAutonomy? = .stop, seed: QuickActionDispatchResult? = nil,
        asked: SeedLog = SeedLog()
    ) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("autonomy-rpc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        var config = AppConfig()
        if seed != nil {
            try ExperimentFlags.startTrial(.sessionAutonomy, now: Date(), in: &config)
            try ConfigStore.saveConfig(config, devRoot: dir.path)
        }
        let session = Session(name: "feature/x", kind: .work, autonomy: autonomy)
        let appState = AppState()
        appState.sessions = [session]
        let store = JSONStore.temporary()
        store.mutate { $0.sessions = [session] }
        var tracker: IssueTracker?
        if let seed {
            let made = IssueTracker(appState: appState, providerManager: ProviderManager(), store: store)
            made.mergeWithoutReviewConfigProvider = { config }
            made.onAutonomySeed = { _, mode in
                asked.modes.append(mode)
                return seed
            }
            tracker = made
        }
        let handlers = makeAutonomyHandlers(
            appState: appState, sessionService: SessionService(store: store, appState: appState),
            tracker: tracker, devRoot: dir.path)
        return Fixture(appState: appState, session: session, handlers: handlers)
    }

    final class SeedLog: @unchecked Sendable {
        var modes: [SessionAutonomy] = []
    }

    @Test(arguments: ["send", nil] as [String?])
    func aSessionCannotLoosenItsOwnMode(_ mode: String?) async throws {
        let f = try fixture()
        do {
            _ = try await f.setAutonomy(mode, from: f.session.id)
            Issue.record("a session loosened its own mode")
        } catch DaemonRPCError.applicationError(let message) {
            #expect(message.contains("can't change its own merge mode"))
            #expect(!message.contains("crow set-autonomy"), "names no way round it")
        }
        #expect(f.stored == .stop)
    }

    @Test func aSessionMayTightenItsOwnModeToFullStop() async throws {
        let f = try fixture(autonomy: .send)
        let body = try await f.setAutonomy("stop", from: f.session.id)
        #expect(body["ok"] == .bool(true))
        #expect(f.stored == .stop)
    }

    @Test func theOperatorAndAManagerSetItFreely() async throws {
        let f = try fixture()
        _ = try await f.setAutonomy("send", from: nil)
        #expect(f.stored == .send)
        _ = try await f.setAutonomy("stop", from: UUID())
        _ = try await f.setAutonomy("send", from: UUID())
        #expect(f.stored == .send)
    }

    /// crow#1817 review round 2: the menu's change (and the CLI's) reaches the
    /// agent from crowd itself, at once, and only once per mode.
    @Test func setAutonomyGivesTheAgentItsNewContract() async throws {
        let asked = SeedLog()
        let f = try fixture(autonomy: .stop, seed: .sent, asked: asked)
        let body = try await f.setAutonomy("send", from: nil)
        #expect(body["seed"] != nil)
        #expect(body["seed_delivery"] == .string("sent"))
        #expect(asked.modes == [.send])
        #expect(f.seeded == .send)
        let again = try await f.setAutonomy("send", from: nil)
        #expect(again["seed_delivery"] == .string("given"))
        #expect(asked.modes == [.send])
    }

    @Test func aSeedTheAgentCantTakeYetIsReportedPendingOrHeld() async throws {
        let pending = try fixture(autonomy: nil, seed: .noManagedTerminal)
        #expect(try await pending.setAutonomy("send", from: nil)["seed_delivery"] == .string("pending"))
        #expect(pending.seeded == nil)
        let held = try fixture(autonomy: nil, seed: .heldForAgentExited)
        #expect(try await held.setAutonomy("send", from: nil)["seed_delivery"] == .string("held"))
        #expect(held.seeded == nil)
    }

    /// crowd's wiring: the seed hook goes to the auto-respond coordinator, and
    /// a held seed that reaches the agent is marked given.
    @Test func crowdWiresSeedDeliveryToAutoRespond() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("autonomy-wire-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let session = Session(name: "feature/x", kind: .work)
        let appState = AppState()
        appState.sessions = [session]
        let tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: .temporary())
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(), settingsProvider: { AutoRespondSettings() })
        CrowDaemon.wireTrackerAutomations(
            tracker: tracker, appState: appState, devRoot: dir.path, autoRespond: coordinator)
        #expect(tracker.onAutonomySeed != nil)
        coordinator.onPromptDelivered?(session.id, QuickActionPrompts.autonomySeedPromptKey(mode: .stop))
        #expect(appState.sessions.first?.autonomySeeded == .stop)
        // Without a coordinator there is nowhere to send it.
        let bare = IssueTracker(appState: AppState(), providerManager: ProviderManager(), store: .temporary())
        CrowDaemon.wireTrackerAutomations(tracker: bare, appState: AppState(), devRoot: dir.path)
        #expect(bare.onAutonomySeed == nil)
    }
}
