import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import CrowProvider
import Foundation
import Testing
@testable import CrowDaemon

/// `set-autonomy` (crow#1817, crow#1977): a session may only tighten its own
/// merge setting. Loosening it is the operator's call (the web UI, or a
/// Manager). The CLI names its `$CROW_SESSION_ID` as `from_session`. A
/// changed setting's contract goes to the session's agent from crowd itself.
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

        @MainActor var stored: SessionAutonomy? { appState.sessions.first { $0.id == session.id }?.mergeSetting?.mode }
        @MainActor var seeded: SessionAutonomy? { appState.sessions.first { $0.id == session.id }?.mergeSettingSeeded }
    }

    /// With `seed`, the tracker has a seed hook, which
    /// answers `seed` and records each mode it was asked to send.
    func fixture(
        setting: SessionAutonomy? = .hold, seed: QuickActionDispatchResult? = nil,
        asked: SeedLog = SeedLog(), kind: SessionKind = .work, prURL: String? = nil
    ) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("autonomy-rpc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let session = Session(
            name: "feature/x", kind: kind,
            mergeSetting: setting.map {
                StoredMergeSetting(mode: $0, source: .set, label: prURL.map { .init(prURL: $0, present: false) })
            })
        let appState = AppState()
        appState.sessions = [session]
        if let prURL {
            appState.links[session.id] = [
                SessionLink(sessionID: session.id, label: "PR", url: prURL, linkType: .pr)]
        }
        let store = JSONStore.temporary()
        store.mutate { $0.sessions = [session] }
        let tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: store)
        tracker.mergeWithoutReviewConfigProvider = { AppConfig() }
        if let seed {
            tracker.onAutonomySeed = { _, mode in
                asked.modes.append(mode)
                return seed
            }
        }
        let handlers = makeAutonomyHandlers(appState: appState, tracker: tracker, devRoot: dir.path)
        return Fixture(appState: appState, session: session, handlers: handlers)
    }

    final class SeedLog: @unchecked Sendable {
        var modes: [SessionAutonomy] = []
    }

    @Test(arguments: ["ship", "send", "ask", nil] as [String?])
    func aSessionCannotLoosenItsOwnSetting(_ word: String?) async throws {
        let f = try fixture()
        do {
            _ = try await f.setAutonomy(word, from: f.session.id)
            Issue.record("a session loosened its own setting")
        } catch DaemonRPCError.applicationError(let message) {
            #expect(message.contains("can only tighten"))
            #expect(!message.contains("crow set-autonomy"), "names no way round it")
        }
        #expect(f.stored == .hold)
    }

    @Test(arguments: ["hold", "stop", "ask"])
    func aSessionMayTightenItsOwnSetting(_ word: String) async throws {
        let f = try fixture(setting: .ship)
        let body = try await f.setAutonomy(word, from: f.session.id)
        #expect(body["ok"] == .bool(true))
        #expect(f.stored == SessionAutonomy(argument: word))
    }

    @Test func theOperatorAndAManagerSetItFreely() async throws {
        let f = try fixture()
        let body = try await f.setAutonomy("ship", from: nil)
        #expect(body["autonomy"] == .string("ship"))
        #expect(body["autonomy_source"] == .string("set"))
        #expect(f.stored == .ship)
        _ = try await f.setAutonomy("hold", from: UUID())
        _ = try await f.setAutonomy("ask", from: UUID())
        #expect(f.stored == .ask)
    }

    /// crow#2089. The PR is on a host no provider reads, so nothing leaves
    /// this machine (ADR 0012).
    @Test func aManagerHasASettingOnlyWithAPRLinked() async throws {
        let none = try fixture(setting: nil, kind: .manager)
        do {
            _ = try await none.setAutonomy("ship", from: nil)
            Issue.record("a Manager with no PR took a setting")
        } catch DaemonRPCError.applicationError(let message) {
            #expect(message.contains("this Manager has no PR linked"))
        }
        #expect(none.stored == nil)

        let url = "https://git.example.invalid/acme/api/pull/9"
        let asked = SeedLog()
        let f = try fixture(setting: .hold, seed: .sent, asked: asked, kind: .manager, prURL: url)
        for word in ["ship", "ask"] {
            do {
                _ = try await f.setAutonomy(word, from: f.session.id)
                Issue.record("a Manager loosened its own setting")
            } catch DaemonRPCError.applicationError(let message) {
                #expect(message.contains("can only tighten"))
            }
        }
        #expect(f.stored == .hold)
        for word in ["ask", "ship", "hold"] {
            #expect(try await f.setAutonomy(word, from: nil)["autonomy"] == .string(word))
        }
        #expect(asked.modes.isEmpty, "Crow types nothing into a Manager about its PR")
    }

    /// crow#1817's words keep working and answer with the new ones.
    @Test func theOlderWordsMapOntoTheSettings() async throws {
        let f = try fixture(setting: .ask)
        #expect(try await f.setAutonomy("send", from: nil)["autonomy"] == .string("ship"))
        #expect(try await f.setAutonomy("full-stop", from: nil)["autonomy"] == .string("hold"))
    }

    /// crow#1817 review round 2: the menu's change (and the CLI's) reaches the
    /// agent from crowd itself, at once, and only once per setting.
    @Test func setAutonomyGivesTheAgentItsNewContract() async throws {
        let asked = SeedLog()
        let f = try fixture(setting: .hold, seed: .sent, asked: asked)
        let body = try await f.setAutonomy("ship", from: nil)
        #expect(body["seed"] != nil)
        #expect(body["seed_delivery"] == .string("sent"))
        #expect(asked.modes == [.ship])
        #expect(f.seeded == .ship)
        let again = try await f.setAutonomy("ship", from: nil)
        #expect(again["seed_delivery"] == .string("given"))
        #expect(asked.modes == [.ship])
    }

    @Test func aSeedTheAgentCantTakeYetIsReportedPendingOrHeld() async throws {
        let pending = try fixture(setting: nil, seed: .noManagedTerminal)
        #expect(try await pending.setAutonomy("ship", from: nil)["seed_delivery"] == .string("pending"))
        #expect(pending.seeded == nil)
        let held = try fixture(setting: nil, seed: .heldForAgentExited)
        #expect(try await held.setAutonomy("ship", from: nil)["seed_delivery"] == .string("held"))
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
        coordinator.onPromptDelivered?(session.id, QuickActionPrompts.autonomySeedPromptKey(mode: .hold))
        #expect(appState.sessions.first?.mergeSettingSeeded == .hold)
        // Without a coordinator there is nowhere to send it.
        let bare = IssueTracker(appState: AppState(), providerManager: ProviderManager(), store: .temporary())
        CrowDaemon.wireTrackerAutomations(tracker: bare, appState: AppState(), devRoot: dir.path)
        #expect(bare.onAutonomySeed == nil)
    }

    /// MCP's `set_merge_setting` goes through the same setter behind the MCP
    /// guard, so a stdio caller inside the session can't loosen its own.
    @Test func anMCPCallerSetsItBehindTheGuard() async throws {
        let f = try fixture(setting: .ask)
        func call(_ mode: String, _ caller: MCPCaller) async throws -> [String: JSONValue] {
            try await f.handlers["set-autonomy"]!([
                "session_id": .string(f.session.id.uuidString), "autonomy": .string(mode),
                MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "set_merge_setting").json,
            ])
        }
        let token = MCPCaller(kind: .token, credentialID: UUID(), tokenID: UUID(), label: "bot", tokenPrefix: "AbCd1234")
        let body = try await call("ship", token)
        #expect(body["autonomy"] == .string("ship"))
        #expect(body["previous_autonomy"] == .string("ask"))
        #expect(body["pr_url"] == .null)
        #expect(f.stored == .ship)
        let own = MCPCaller.stdio(session: f.session.id)
        _ = try await call("hold", own)
        await #expect(throws: (any Error).self) { _ = try await call("ship", own) }
        #expect(f.stored == .hold)
        f.appState.sessions[0].mcpWritesBlocked = true
        await #expect(throws: (any Error).self) { _ = try await call("ship", token) }
        #expect(f.stored == .hold)
    }
}
