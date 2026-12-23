import CrowCore
import CrowEngine
import CrowGit
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// Trial flags' RPCs (crow#1810): `flag-list`, `flag-set` and `flag-verdict`,
/// against a temporary devRoot and store, the test-only registry and a clock
/// the test moves.
@Suite("Trial flag RPCs (crow#1810)")
@MainActor
struct FlagRPCHandlerTests {
    /// A clock a test can move forward.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ start: Date) { value = start }
        var now: Date { lock.withLock { value } }
        func advance(days: Double) { lock.withLock { value = value.addingTimeInterval(days * 86_400) } }
    }

    let t0 = Date(timeIntervalSince1970: 1_797_000_000)  // 2026-12-11T14:40:00Z
    let sample = ExperimentRegistry.testSample.key
    let global = ExperimentRegistry.testGlobalSample.key

    struct Fixture {
        let root: String
        let appState: AppState
        let store: JSONStore
        let clock: Clock
        let handlers: [String: CommandRouter.Handler]

        func call(_ method: String, _ params: [String: JSONValue] = [:]) async throws -> [String: JSONValue] {
            try await handlers[method]!(params)
        }

        func flag(_ key: String) async throws -> [String: JSONValue] {
            let list = try await call("flag-list")
            let flags = list["flags"]?.arrayValue ?? []
            guard let match = flags.first(where: { $0.objectValue?["key"] == .string(key) })?.objectValue else {
                throw CancellationError()
            }
            return match
        }
    }

    func fixture(sessions: [Session] = [], specs: [ExperimentSpec] = ExperimentRegistry.testSpecs) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flag-rpc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let appState = AppState()
        appState.sessions = sessions
        let store = JSONStore.temporary()
        store.mutate { $0.sessions = sessions }
        let clock = Clock(t0)
        let handlers = makeFlagHandlers(
            appState: appState, store: store, devRoot: dir.path,
            specs: specs, now: { clock.now })
        return Fixture(root: dir.path, appState: appState, store: store, clock: clock, handlers: handlers)
    }

    /// The call is refused with exactly this message.
    func expectRefusal(
        _ expected: String, sourceLocation: SourceLocation = #_sourceLocation,
        _ body: () async throws -> [String: JSONValue]
    ) async {
        do {
            _ = try await body()
            Issue.record("expected a refusal: \(expected)", sourceLocation: sourceLocation)
        } catch DaemonRPCError.invalidParams(let message), DaemonRPCError.applicationError(let message) {
            #expect(message == expected, sourceLocation: sourceLocation)
        } catch {
            Issue.record("unexpected error \(error)", sourceLocation: sourceLocation)
        }
    }

    // MARK: flag-list

    @Test func anInstallWithNoExperimentsBlockListsEveryFlagOff() async throws {
        let f = try fixture()
        let list = try await f.call("flag-list")
        #expect(list["now"] == .string("2026-12-11T14:40:00Z"))
        #expect(list["waiting"] == .int(0))
        #expect(list["needs_verdict"] == .int(0))
        #expect(list["config_readable"] == .bool(true))
        let flags = list["flags"]?.arrayValue?.compactMap(\.objectValue) ?? []
        #expect(flags.map { $0["key"] } == [.string(sample), .string(global)])
        for flag in flags {
            #expect(flag["state"] == .string("off"))
            #expect(flag["enabled"] == .bool(false))
            #expect(flag["started_at"] == .null)
            #expect(flag["expires_at"] == .null)
            #expect(flag["days_left"] == .null)
            #expect(flag["verdict"] == .null)
            #expect(flag["owner"] == .string("dgershman"))
            #expect(flag["metric"]?.stringValue?.isEmpty == false)
            #expect(flag["issue_url"] == .string("https://github.com/corveil/crow/issues/1810"))
        }
        #expect(flags.first?["scope"] == .string("perSession"))
        #expect(flags.last?["scope"] == .string("global"))
    }

    @Test func anUnreadableConfigSaysSoAndListsEveryFlagOff() async throws {
        let f = try fixture()
        try Data("{not json".utf8).write(to: URL(fileURLWithPath: f.root).appendingPathComponent(".claude/config.json"))
        let list = try await f.call("flag-list")
        #expect(list["config_readable"] == .bool(false))
        #expect(try await f.flag(sample)["state"] == .string("off"))
        // And a write refuses rather than replacing the file with defaults.
        await #expect(throws: DaemonRPCError.self) {
            try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true)])
        }
    }

    // MARK: flag-set (global)

    /// crow#1833: second-PR offers exist only while `threads.children` is on.
    /// Turning it off, or killing it, takes them away at once rather than at
    /// the next poll; turning another flag on leaves them.
    @Test func turningThreadsChildrenOffDropsTheSecondPROffers() async throws {
        let parent = Session(name: "app-work", kind: .work)
        let children = ExperimentSpec.threadsChildren.key
        let f = try fixture(sessions: [parent], specs: ExperimentRegistry.testSpecs + [.threadsChildren])
        let offer = SessionPROffer(
            sessionID: parent.id, url: "https://github.com/acme/infra/pull/42", number: 42, repo: "acme/infra",
            branch: "feature/infra", reasons: [.worktree], since: t0)

        _ = try await f.call("flag-set", ["key": .string(children), "enabled": .bool(true)])
        f.appState.prOffers = [parent.id: [offer]]
        _ = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true)])
        #expect(f.appState.prOffers[parent.id] == [offer])

        _ = try await f.call("flag-set", ["key": .string(children), "enabled": .bool(false)])
        #expect(f.appState.prOffers.isEmpty)

        _ = try await f.call("flag-set", ["key": .string(children), "enabled": .bool(true)])
        f.appState.prOffers = [parent.id: [offer]]
        _ = try await f.call("flag-verdict", ["key": .string(children), "verdict": .string("kill")])
        #expect(f.appState.prOffers.isEmpty)
    }

    @Test func onStartsASevenDayTrialAndWritesConfig() async throws {
        let f = try fixture()
        let result = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true)])
        let flag = try #require(result["flag"]?.objectValue)
        #expect(flag["state"] == .string("on"))
        #expect(flag["enabled"] == .bool(true))
        #expect(flag["started_at"] == .string("2026-12-11T14:40:00Z"))
        #expect(flag["expires_at"] == .string("2026-12-18T14:40:00Z"))
        #expect(flag["days_left"] == .int(7))
        #expect(flag["waiting"] == .bool(false))

        let stored = try #require(ConfigStore.loadConfig(devRoot: f.root)?.experiments[sample])
        #expect(stored.enabled)
        #expect(stored.startedAt == t0)
        #expect(ExperimentFlags.isOn(ExperimentRegistry.testSample, in: ConfigStore.loadConfig(devRoot: f.root)!))
    }

    @Test func daysSetsTheLengthAndMustBeOneToThirty() async throws {
        let f = try fixture()
        _ = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true), "days": .int(1)])
        #expect(try await f.flag(sample)["expires_at"] == .string("2026-12-12T14:40:00Z"))
        for days in [0, 31, -3] {
            await expectRefusal("A trial runs 1 to 30 days (got \(days)).") {
                try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true), "days": .int(days)])
            }
        }
        await #expect(throws: DaemonRPCError.self) {
            try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true), "days": .string("7")])
        }
        await #expect(throws: DaemonRPCError.self, "off takes no days") {
            try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(false), "days": .int(3)])
        }
    }

    @Test func anUnknownKeyIsRefusedWithTheKnownKeys() async throws {
        let f = try fixture()
        await expectRefusal("Unknown flag 'sample.trail'. Known flags: sample.globalTrial, sample.trial.") {
            try await f.call("flag-set", ["key": .string("sample.trail"), "enabled": .bool(true)])
        }
        await #expect(throws: DaemonRPCError.self) {
            try await f.call("flag-verdict", ["key": .string("nope.flag"), "verdict": .string("keep")])
        }
        await #expect(throws: DaemonRPCError.self, "no key") {
            try await f.call("flag-set", ["enabled": .bool(true)])
        }
        await #expect(throws: DaemonRPCError.self, "no enabled") {
            try await f.call("flag-set", ["key": .string(sample)])
        }
        #expect(ConfigStore.loadConfig(devRoot: f.root) == nil, "nothing was written")
    }

    @Test func offEndsTheTrial() async throws {
        let f = try fixture()
        _ = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true)])
        let result = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(false)])
        let flag = try #require(result["flag"]?.objectValue)
        #expect(flag["state"] == .string("off"))
        #expect(flag["expires_at"] == .null)
        #expect(ConfigStore.loadConfig(devRoot: f.root)?.experiments[sample] == ExperimentState())
    }

    @Test func pastExpiryWithNoVerdictStaysOnAndWaits() async throws {
        let f = try fixture()
        _ = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true), "days": .int(1)])
        f.clock.advance(days: 2)
        let list = try await f.call("flag-list")
        #expect(list["needs_verdict"] == .int(1))
        #expect(list["waiting"] == .int(1))
        let flag = try await f.flag(sample)
        #expect(flag["state"] == .string("needs_verdict"))
        #expect(flag["enabled"] == .bool(true))
        #expect(flag["days_left"] == .int(0))
        #expect(flag["waiting"] == .bool(true))
    }

    @Test func aTrialWithinTwoDaysOfExpiryWaits() async throws {
        let f = try fixture()
        _ = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true)])
        f.clock.advance(days: 5.5)
        let flag = try await f.flag(sample)
        #expect(flag["state"] == .string("on"))
        #expect(flag["days_left"] == .int(2))
        #expect(flag["expiring_soon"] == .bool(true))
        #expect(flag["waiting"] == .bool(true))
    }

    // MARK: flag-verdict

    @Test func killTurnsItOffAndKeepLeavesItOn() async throws {
        let f = try fixture()
        _ = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true)])
        f.clock.advance(days: 8)
        var result = try await f.call("flag-verdict", [
            "key": .string(sample), "verdict": .string("kill"), "note": .string("no movement"), "by": .string("Ada"),
        ])
        var flag = try #require(result["flag"]?.objectValue)
        #expect(flag["state"] == .string("killed"))
        #expect(flag["enabled"] == .bool(false))
        #expect(flag["verdict"] == .string("kill"))
        #expect(flag["verdict_at"] == .string("2026-12-19T14:40:00Z"))
        #expect(flag["verdict_by"] == .string("Ada"))
        #expect(flag["note"] == .string("no movement"))
        #expect(flag["started_at"] == .string("2026-12-11T14:40:00Z"), "the trial it judged stays listed")
        #expect(flag["days_left"] == .null)
        #expect(flag["waiting"] == .bool(false))
        #expect(!ExperimentFlags.isOn(ExperimentRegistry.testSample, in: ConfigStore.loadConfig(devRoot: f.root)!))

        result = try await f.call("flag-verdict", ["key": .string(sample), "verdict": .string("keep")])
        flag = try #require(result["flag"]?.objectValue)
        #expect(flag["state"] == .string("kept"))
        #expect(flag["enabled"] == .bool(true))
        #expect(flag["note"] == .null, "a new verdict replaces the note")
    }

    @Test func aVerdictOutlivesALaterOffOrOnUntilItIsRecorded() async throws {
        // The control room records verdicts on its next run, so one given
        // before an `off` or a new `on` must still be listed then.
        let f = try fixture()
        #expect(try await f.flag(sample)["earlier_verdicts"] == .array([]))
        _ = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true)])
        f.clock.advance(days: 1)
        _ = try await f.call("flag-verdict", [
            "key": .string(sample), "verdict": .string("keep"), "note": .string("moved it"), "by": .string("Ada"),
        ])
        f.clock.advance(days: 1)
        _ = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(false)])
        f.clock.advance(days: 1)
        let result = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true)])
        let flag = try #require(result["flag"]?.objectValue)
        #expect(flag["state"] == .string("on"))
        #expect(flag["verdict"] == .null, "the new trial has no verdict yet")
        #expect(flag["started_at"] == .string("2026-12-14T14:40:00Z"))
        #expect(flag["earlier_verdicts"] == .array([.object([
            "started_at": .string("2026-12-11T14:40:00Z"),
            "expires_at": .string("2026-12-18T14:40:00Z"),
            "verdict": .string("keep"),
            "verdict_at": .string("2026-12-12T14:40:00Z"),
            "verdict_by": .string("Ada"),
            "note": .string("moved it"),
        ])]))
    }

    @Test func aVerdictNeedsATrialAndAKnownVerdict() async throws {
        let f = try fixture()
        await expectRefusal("'sample.trial' has no trial to judge: start one with crow flag on sample.trial.") {
            try await f.call("flag-verdict", ["key": .string(sample), "verdict": .string("keep")])
        }
        _ = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true)])
        await #expect(throws: DaemonRPCError.self) {
            try await f.call("flag-verdict", ["key": .string(sample), "verdict": .string("maybe")])
        }
        await #expect(throws: DaemonRPCError.self) {
            try await f.call("flag-verdict", [
                "key": .string(sample), "verdict": .string("keep"),
                "note": .string(String(repeating: "x", count: maxVerdictNoteLength + 1)),
            ])
        }
    }

    @Test func theVerdictDefaultsToTheCorveilUser() async throws {
        let f = try fixture()
        var seed = AppConfig()
        seed.corveilConnection = CorveilConnection(
            baseURL: "https://corveil.example",
            connectedUser: CorveilConnectedUser(id: "u1", email: "ada@example.com", name: "Ada Lovelace"))
        try ConfigStore.saveConfig(seed, devRoot: f.root)
        _ = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true)])
        let result = try await f.call("flag-verdict", ["key": .string(sample), "verdict": .string("kill")])
        #expect(result["flag"]?.objectValue?["verdict_by"] == .string("Ada Lovelace"))
        #expect(ConfigStore.loadConfig(devRoot: f.root)?.corveilConnection?.baseURL == "https://corveil.example",
                "the rest of the config survives")
    }

    // MARK: flag-set (per session)

    @Test func aSessionOverrideIsStoredListedAndCleared() async throws {
        let session = Session(name: "trial-session")
        let f = try fixture(sessions: [session])
        let id = JSONValue.string(session.id.uuidString)

        var result = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true), "session_id": id])
        var flag = try #require(result["flag"]?.objectValue)
        #expect(flag["state"] == .string("off"), "an override doesn't start a trial")
        #expect(flag["overrides"] == .array([.object([
            "session_id": id, "session_name": .string("trial-session"), "on": .bool(true),
        ])]))
        #expect(f.appState.sessions.first?.experimentOverrides == [sample: true])
        #expect(f.store.data.sessions.first?.experimentOverrides == [sample: true])
        let config = ConfigStore.loadConfig(devRoot: f.root) ?? AppConfig()
        #expect(ExperimentFlags.isOn(ExperimentRegistry.testSample, session: f.appState.sessions.first, in: config))
        #expect(!ExperimentFlags.isOn(ExperimentRegistry.testSample, in: config))

        result = try await f.call("flag-set", ["key": .string(sample), "clear": .bool(true), "session_id": id])
        flag = try #require(result["flag"]?.objectValue)
        #expect(flag["overrides"] == .array([]))
        #expect(f.appState.sessions.first?.experimentOverrides == nil)
        #expect(f.store.data.sessions.first?.experimentOverrides == nil)
    }

    @Test func aSessionOverrideIsRefusedWhereItCantApply() async throws {
        let session = Session(name: "s")
        let f = try fixture(sessions: [session])
        let id = JSONValue.string(session.id.uuidString)
        await expectRefusal("'sample.globalTrial' is a global flag: it has no per-session override. Leave out --session.") {
            try await f.call("flag-set", ["key": .string(global), "enabled": .bool(true), "session_id": id])
        }
        await #expect(throws: DaemonRPCError.self, "days with a session") {
            try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true), "days": .int(3), "session_id": id])
        }
        await #expect(throws: DaemonRPCError.self, "not a UUID") {
            try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true), "session_id": .string("x")])
        }
        await expectRefusal("Session not found") {
            try await f.call("flag-set", [
                "key": .string(sample), "enabled": .bool(true), "session_id": .string(UUID().uuidString),
            ])
        }
        await #expect(throws: DaemonRPCError.self, "clear needs a session") {
            try await f.call("flag-set", ["key": .string(sample), "clear": .bool(true)])
        }
        _ = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true)])
        _ = try await f.call("flag-verdict", ["key": .string(sample), "verdict": .string("kill")])
        await #expect(throws: DaemonRPCError.self, "a killed flag can't be turned on in a session") {
            try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true), "session_id": id])
        }
        #expect(f.appState.sessions.first?.experimentOverrides == nil)
    }

    // MARK: set-config

    @Test func aSetConfigSaveKeepsTheStoredExperimentsBlock() async throws {
        let f = try fixture()
        let router = makeCommandRouter(
            appState: AppState(), store: JSONStore.temporary(), git: GitManager(), devRoot: f.root, cockpit: nil)
        _ = try await f.call("flag-set", ["key": .string(sample), "enabled": .bool(true)])
        let stored = try #require(ConfigStore.loadConfig(devRoot: f.root))

        // A Settings modal opened before the trial started saves its stale copy.
        var stale = stored
        stale.experiments = [:]
        stale.chatView.enabled = true
        let json = String(data: try JSONEncoder().encode(stale), encoding: .utf8)!
        let response = await router.handle(request: JSONRPCRequest(
            id: 1, method: "set-config", params: ["config": .string(json)]))
        #expect(response.error == nil)
        let saved = try #require(ConfigStore.loadConfig(devRoot: f.root))
        #expect(saved.chatView.enabled, "the rest of the save lands")
        #expect(saved.experiments == stored.experiments, "the trial isn't rolled back")

        // And the get-config → set-config round trip leaves it as it was.
        let get = await router.handle(request: JSONRPCRequest(id: 2, method: "get-config", params: [:]))
        let fetched = try #require(get.result?["config"]?.stringValue)
        let roundTrip = await router.handle(request: JSONRPCRequest(
            id: 3, method: "set-config", params: ["config": .string(fetched)]))
        #expect(roundTrip.error == nil)
        #expect(ConfigStore.loadConfig(devRoot: f.root)?.experiments == stored.experiments)
    }

    @Test func theDaemonRouterRegistersTheFlagVerbs() {
        let router = makeCommandRouter(
            appState: AppState(), store: JSONStore.temporary(), git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil)
        for method in ["flag-list", "flag-set", "flag-verdict"] {
            #expect(router.methodNames.contains(method), "\(method)")
        }
    }
}
