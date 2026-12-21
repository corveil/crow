import Foundation
import Testing
import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
import CrowProvider
import CrowEngine
@testable import CrowDaemon

/// The primary Manager's lock (crow#1805): with `deterministicDispatch.enabled`
/// on, crowd's own verbs refuse to type into, relaunch or restart the primary,
/// each with an error that names the flag, and `list-dispatch-log` serves the
/// persisted log. With the flag off the same verbs are today's.
///
/// The primary here has no terminal. Nothing reaches tmux: a refused call
/// stops before it, and the flag-off calls used are ones that answer without
/// a pane (ADR 0012).
@Suite("Primary Manager lock routing (crow#1805)")
struct PrimaryManagerLockRoutingTests {

    private func devRoot(flag: Bool) -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crowd-lock-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var config = AppConfig()
        config.workspaces = [WorkspaceInfo(name: "corveil", alwaysInclude: ["corveil/*"])]
        config.defaults.managerWorkspace = "corveil"
        config.deterministicDispatch.enabled = flag
        try? ConfigStore.saveConfig(config, devRoot: dir)
        return dir
    }

    @MainActor
    private func harness(devRoot: String, log: DispatchLog? = nil) -> (CommandRouter, AppState, SessionTerminal) {
        let appState = AppState()
        appState.sessions = [Session(id: AppState.managerSessionID, name: "Manager", kind: .manager)]
        let terminal = SessionTerminal(
            sessionID: AppState.managerSessionID, name: "Manager", cwd: devRoot, isManaged: true)
        appState.terminals[AppState.managerSessionID] = [terminal]
        let store = JSONStore.temporary()
        let service = SessionService(
            store: store, appState: appState, providerManager: ProviderManager(), hostBridge: NoopHostBridge())
        let router = makeCommandRouter(
            appState: appState, store: store, git: GitManager(), devRoot: devRoot, cockpit: nil,
            sessionService: service, dispatchLog: log)
        return (router, appState, terminal)
    }

    @MainActor
    private func call(
        _ router: CommandRouter, _ method: String, _ params: [String: JSONValue] = [:]
    ) async -> JSONRPCResponse {
        await router.handle(request: JSONRPCRequest(id: 1, method: method, params: params))
    }

    private func namesTheFlag(_ resp: JSONRPCResponse) -> Bool {
        resp.error?.message.contains("deterministicDispatch.enabled") == true
            && resp.error?.message.contains("--deterministic-dispatch false") == true
    }

    static let primary = JSONValue.string(AppState.managerSessionID.uuidString)

    // MARK: - Lifecycle verbs

    @Test @MainActor func launchAgentOnTheLockedPrimaryIsRefused() async {
        for flag in [true, false] {
            let root = devRoot(flag: flag)
            defer { try? FileManager.default.removeItem(atPath: root) }
            let (router, _, terminal) = harness(devRoot: root)
            let resp = await call(router, "launch-agent", ["terminal_id": .string(terminal.id.uuidString)])
            if flag {
                #expect(namesTheFlag(resp), "\(resp.error?.message ?? "no error")")
            } else {
                // Off: today's path. The terminal isn't shell-ready, so the
                // launch is a no-op that answers ok.
                #expect(resp.error == nil, "\(resp.error?.message ?? "")")
            }
        }
    }

    @Test @MainActor func restartManagerIsRefusedWithTheFlagOn() async {
        let root = devRoot(flag: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (router, appState, _) = harness(devRoot: root)
        let resp = await call(router, "restart-manager")
        #expect(namesTheFlag(resp), "\(resp.error?.message ?? "no error")")
        // Its terminal is still there: nothing was torn down.
        #expect(appState.terminals[AppState.managerSessionID]?.count == 1)
    }

    @Test @MainActor func handoffAgentOnTheLockedPrimaryIsRefused() async {
        let root = devRoot(flag: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (router, _, _) = harness(devRoot: root)
        let resp = await call(router, "handoff-agent", ["session_id": Self.primary, "agent_kind": .string("codex")])
        #expect(namesTheFlag(resp), "\(resp.error?.message ?? "no error")")
    }

    // MARK: - Scratch

    @Test @MainActor func linkingAScratchItemToTheLockedPrimaryIsRefused() async throws {
        for flag in [true, false] {
            let root = devRoot(flag: flag)
            defer { try? FileManager.default.removeItem(atPath: root) }
            let (router, _, _) = harness(devRoot: root)
            let added = await call(router, "todo-add", ["text": .string("a thought")])
            let id = try #require(added.result?["todo"]?.objectValue?["id"]?.stringValue)
            let resp = await call(router, "todo-link", [
                "todo_id": .string(id), "type": .string("session"), "session_id": Self.primary,
            ])
            if flag {
                #expect(namesTheFlag(resp), "\(resp.error?.message ?? "no error")")
            } else {
                #expect(resp.error == nil, "\(resp.error?.message ?? "")")
            }
        }
    }

    @Test @MainActor func talkingToTheLockedPrimaryIsRefused() async throws {
        // Linked with the flag off, then talked to with it on.
        let root = devRoot(flag: false)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (router, _, _) = harness(devRoot: root)
        let added = await call(router, "todo-add", ["text": .string("a thought")])
        let id = try #require(added.result?["todo"]?.objectValue?["id"]?.stringValue)
        let linked = await call(router, "todo-link", [
            "todo_id": .string(id), "type": .string("session"), "session_id": Self.primary,
        ])
        #expect(linked.error == nil)

        var config = try #require(ConfigStore.loadConfig(devRoot: root))
        config.deterministicDispatch.enabled = true
        try ConfigStore.saveConfig(config, devRoot: root)

        let resp = await call(router, "todo-talk", ["todo_id": .string(id), "text": .string("hello")])
        #expect(namesTheFlag(resp), "\(resp.error?.message ?? "no error")")
    }

    // MARK: - Jobs

    @Test @MainActor func aManagerJobAimedAtTheLockedPrimaryIsRefusedWhenSaved() async {
        for flag in [true, false] {
            let root = devRoot(flag: flag)
            defer { try? FileManager.default.removeItem(atPath: root) }
            let (router, _, _) = harness(devRoot: root)
            let resp = await call(router, "job-add", [
                "name": .string("nightly-\(flag)"), "manager": Self.primary,
                "prompts": .array([.string("Check the board.")]), "schedule": .object(["type": .string("interval"), "seconds": .int(3600)]),
            ])
            if flag {
                #expect(resp.error?.code == RPCErrorCode.invalidParams)
                #expect(namesTheFlag(resp), "\(resp.error?.message ?? "no error")")
                #expect(ConfigStore.loadConfig(devRoot: root)?.jobs.isEmpty == true)
            } else {
                #expect(resp.error == nil, "\(resp.error?.message ?? "")")
                #expect(ConfigStore.loadConfig(devRoot: root)?.jobs.count == 1)
            }
        }
    }

    // MARK: - The dispatch log

    @Test @MainActor func listDispatchLogServesThePersistedLog() async throws {
        let root = devRoot(flag: true)
        let logDir = URL(fileURLWithPath: root).appendingPathComponent("log")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let log = DispatchLog(directory: logDir)
        try log.record(DispatchLogEntry(
            at: Date(), url: "https://github.com/corveil/crow/issues/1", origin: DispatchOrigin.auto.rawValue,
            explore: false, status: "ok", sessionID: UUID(), sessionName: "crow-1-fix"))
        let (router, _, _) = harness(devRoot: root, log: log)

        let resp = await call(router, "list-dispatch-log")
        #expect(resp.error == nil, "\(resp.error?.message ?? "")")
        #expect(resp.result?["locked"] == .bool(true))
        let entries = try #require(resp.result?["entries"]?.arrayValue)
        #expect(entries.count == 1)
        #expect(entries.first?.objectValue?["origin"] == .string("crow:auto"))

        // A router built without a log says so.
        let (bare, _, _) = harness(devRoot: root)
        #expect(await call(bare, "list-dispatch-log").error != nil)
    }

    /// The live dispatcher records each finished dispatch in the log it was
    /// given, failures included.
    @Test func theLiveDispatcherRecordsIntoTheLog() async throws {
        let root = devRoot(flag: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let log = DispatchLog(directory: URL(fileURLWithPath: root).appendingPathComponent("log"))
        let d = await MainActor.run {
            makeLiveDispatcher(
                appState: AppState(), devRoot: root, eventHub: EventHub(), io: StartWorkRPCHandlerTests.offline,
                log: log)
        }
        _ = await d.dispatch(DispatchRequest(url: "https://github.com/acme/api/issues/45", origin: .scratch))
        let entry = try #require(log.entries().first)
        #expect(entry.status == "error")
        #expect(entry.step == "resolve_workspace")
        #expect(entry.origin == "scratch")
        // A new instance on the same folder, as after a crowd restart.
        #expect(DispatchLog(directory: log.directory).entries() == log.entries())
    }
}
