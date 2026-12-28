import Foundation
import Testing
import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
import CrowProvider
import CrowEngine
@testable import CrowDaemon

/// Deterministic dispatch routing (crow#1804, crow#1988): `work-on-issue`,
/// `batch-work-on-issues`, `todo-work` and MCP `start_work` hand their URLs to
/// the dispatcher, and never type into the primary Manager. There is no flag:
/// a config from before crow#1988 that turned it off changes nothing.
///
/// The primary here has no terminal and is not on the SDK runtime. Typing into
/// it would answer "The Manager is still starting", so an ok answer proves
/// the line never went there. `start-work` is a stub, so nothing runs
/// `setup.sh` (ADR 0012).
@Suite("Deterministic dispatch routing (crow#1804)")
struct DeterministicDispatchRoutingTests {

    final class Runs: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [StartWorkRequest] = []
        func append(_ request: StartWorkRequest) { lock.lock(); items.append(request); lock.unlock() }
        var all: [StartWorkRequest] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private func devRoot() -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crowd-dispatch-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var config = AppConfig()
        config.workspaces = [WorkspaceInfo(name: "corveil", alwaysInclude: ["corveil/*"])]
        config.defaults.managerWorkspace = "corveil"
        try? ConfigStore.saveConfig(config, devRoot: dir)
        // As a config last saved by an older crowd with the flag off.
        let file = URL(fileURLWithPath: dir).appendingPathComponent(".claude/config.json")
        if let data = try? Data(contentsOf: file),
           var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            json["deterministicDispatch"] = ["enabled": false]
            try? JSONSerialization.data(withJSONObject: json).write(to: file)
        }
        return dir
    }

    private func dispatcher(_ runs: Runs) -> DeterministicDispatcher {
        DeterministicDispatcher(io: .init(
            run: { request in
                runs.append(request)
                return [
                    "status": .string("ok"), "session_id": .string(UUID().uuidString),
                    "worktree_path": .string("/dev/corveil/crow-1-x"), "retries": .array([]),
                ]
            },
            sessionName: { _ in nil },
            notify: { _, _, _ in },
            log: { _ in }))
    }

    /// A primary Manager with no terminal, a SessionService (the board verbs
    /// need tmux), and a router over `devRoot`.
    @MainActor
    private func harness(
        devRoot: String, dispatcher: DeterministicDispatcher?
    ) -> (CommandRouter, JSONStore, AppState) {
        let appState = AppState()
        appState.sessions = [Session(id: AppState.managerSessionID, name: "Manager", kind: .manager)]
        let store = JSONStore.temporary()
        let service = SessionService(
            store: store, appState: appState, providerManager: ProviderManager(), hostBridge: NoopHostBridge())
        let router = makeCommandRouter(
            appState: appState, store: store, git: GitManager(), devRoot: devRoot, cockpit: nil,
            sessionService: service, dispatcher: dispatcher)
        return (router, store, appState)
    }

    @MainActor
    private func call(
        _ router: CommandRouter, _ method: String, _ params: [String: JSONValue] = [:]
    ) async -> JSONRPCResponse {
        await router.handle(request: JSONRPCRequest(id: 1, method: method, params: params))
    }

    static let url = "https://github.com/corveil/crow/issues/1804"

    @Test @MainActor func workOnIssueDispatches() async throws {
        let root = devRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let runs = Runs()
        let d = dispatcher(runs)
        let (router, _, _) = harness(devRoot: root, dispatcher: d)

        let resp = await call(router, "work-on-issue", ["url": .string(Self.url), "explore": .bool(true)])
        #expect(resp.error == nil, "\(resp.error?.message ?? "")")
        #expect(resp.result?["route"] == .string("start-work"))
        #expect(resp.result?["status"] == .string("dispatched"))
        await d.waitUntilIdle()
        #expect(runs.all == [StartWorkRequest(url: Self.url, explore: true, unattended: false)])
    }

    /// The board's Cascade starts a work session, and makes no Manager.
    @Test @MainActor func workOnIssueStartsACascadeAndNoManager() async throws {
        let root = devRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let runs = Runs()
        let (router, _, appState) = harness(devRoot: root, dispatcher: dispatcher(runs))

        let resp = await call(router, "work-on-issue", [
            "url": .string(Self.url), "wait": .bool(true), "cascade": .bool(true), "cascade_flags": .string("--gate human"),
        ])
        #expect(resp.error == nil, "\(resp.error?.message ?? "")")
        #expect(resp.result?["status"] == .string("ok"))
        #expect(runs.all == [StartWorkRequest(url: Self.url, cascade: try EpicCascade(flags: "--gate human"))])
        #expect(appState.sessions.filter(\.isManager).count == 1)

        let bad = await call(router, "work-on-issue", [
            "url": .string(Self.url), "cascade": .bool(true), "cascade_flags": .string("; rm"),
        ])
        #expect(bad.error != nil)
        #expect(runs.all.count == 1)
    }

    /// New (crow#1988): the agent, model, effort and mode reach `start-work`,
    /// and `wait` answers with what the setup did.
    @Test @MainActor func workOnIssueTakesNewsChoiceAndWaits() async throws {
        let root = devRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let runs = Runs()
        let (router, _, _) = harness(devRoot: root, dispatcher: dispatcher(runs))

        let resp = await call(router, "work-on-issue", [
            "url": .string(Self.url), "wait": .bool(true), "agent_kind": .string("codex"),
            "model": .string("gpt-x"), "effort": .string("high"), "permission_mode": .string("auto"),
        ])
        #expect(resp.error == nil, "\(resp.error?.message ?? "")")
        #expect(resp.result?["status"] == .string("ok"))
        #expect(resp.result?["route"] == .string("start-work"))
        #expect(resp.result?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)) != nil)
        let choice = try #require(runs.all.first).choice
        #expect(choice.agent == .codex)
        #expect(choice.model == "gpt-x")
        #expect(choice.effort == "high")
        #expect(choice.permissionMode == "auto")
    }

    /// A failed setup is an answer, not an error: New keeps the link and says
    /// what failed.
    @Test @MainActor func aWaitedFailureSaysWhatFailed() async throws {
        let root = devRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let failing = DeterministicDispatcher(io: .init(
            run: { _ in
                [
                    "status": .string("error"), "step": .string("git_worktree_add"),
                    "message": .string("fatal: unexpected"), "partial": .object([:]), "retries": .array([]),
                ]
            },
            sessionName: { _ in nil }, notify: { _, _, _ in },
            config: { ConfigStore.loadConfig(devRoot: root) },
            createManager: { base, _, _ in DispatchFallbackManager(id: UUID(), name: base) }, log: { _ in }))
        let (router, _, _) = harness(devRoot: root, dispatcher: failing)
        let resp = await call(router, "work-on-issue", ["url": .string(Self.url), "wait": .bool(true)])
        #expect(resp.error == nil, "\(resp.error?.message ?? "")")
        #expect(resp.result?["status"] == .string("error"))
        #expect(resp.result?["step"] == .string("git_worktree_add"))
        #expect(resp.result?["message"] == .string("fatal: unexpected"))
        #expect(resp.result?["fallback_manager"]?.objectValue?["name"]?.stringValue?.isEmpty == false)
    }

    @Test @MainActor func aMalformedChoiceStartsNothing() async {
        let root = devRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let runs = Runs()
        let (router, _, _) = harness(devRoot: root, dispatcher: dispatcher(runs))
        for bad: [String: JSONValue] in [
            ["model": .string("--dangerous")], ["model": .int(4)], ["effort": .string("hi\ngh")],
        ] {
            let resp = await call(router, "work-on-issue", bad.merging(["url": .string(Self.url)]) { a, _ in a })
            #expect(resp.error?.code == RPCErrorCode.invalidParams, "\(bad)")
        }
        #expect(runs.all.isEmpty)
    }

    @Test @MainActor func workOnIssueKeepsItsURLCheck() async {
        let root = devRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let runs = Runs()
        let (router, _, _) = harness(devRoot: root, dispatcher: dispatcher(runs))
        let resp = await call(router, "work-on-issue", ["url": .string("https://x/issues/1\nrm -rf")])
        #expect(resp.error?.code == RPCErrorCode.invalidParams)
        #expect(runs.all.isEmpty)
    }

    @Test @MainActor func batchDispatchesEachURLAndReportsEach() async throws {
        let root = devRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let runs = Runs()
        let d = dispatcher(runs)
        let (router, _, _) = harness(devRoot: root, dispatcher: d)
        let urls = ["https://github.com/corveil/crow/issues/1", "https://github.com/corveil/crow/issues/2"]

        let resp = await call(router, "batch-work-on-issues", [
            "urls": .array((urls + [urls[0], "not a url"]).map { .string($0) }),
        ])
        #expect(resp.error == nil, "\(resp.error?.message ?? "")")
        let result = try #require(resp.result)
        #expect(result["route"] == .string("start-work"))
        #expect(result["sent"] == .int(2))
        #expect(result["rejected"] == .array([.string("not a url")]))
        #expect(result["results"] == .array(urls.map {
            .object(["url": .string($0), "status": .string("dispatched")])
        }))
        await d.waitUntilIdle()
        #expect(Set(runs.all.map(\.url)) == Set(urls))
        #expect(runs.all.allSatisfy { !$0.explore && !$0.unattended })
    }

    @Test @MainActor func noDispatcherIsAnErrorNotATypedLine() async {
        let root = devRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (router, _, _) = harness(devRoot: root, dispatcher: nil)
        for (method, params) in [
            ("work-on-issue", ["url": JSONValue.string(Self.url)]),
            ("batch-work-on-issues", ["urls": .array([.string(Self.url)])]),
        ] {
            let resp = await call(router, method, params)
            #expect(resp.error?.message.contains("has no dispatcher") == true, "\(method)")
        }
    }

    @Test @MainActor func scratchWorkDispatches() async throws {
        let root = devRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let runs = Runs()
        let d = dispatcher(runs)
        let (router, _, _) = harness(devRoot: root, dispatcher: d)
        let added = await call(router, "todo-add", ["text": .string("route the board\nmore")])
        let id = try #require(added.result?["todo"]?.objectValue?["id"]?.stringValue)
        _ = await call(router, "todo-link", [
            "todo_id": .string(id), "type": .string("ticket"), "url": .string(Self.url),
        ])

        let resp = await call(router, "todo-work", ["todo_id": .string(id)])
        #expect(resp.error == nil, "\(resp.error?.message ?? "")")
        #expect(resp.result?["route"] == .string("start-work"))
        #expect(resp.result?["todo"]?.objectValue?["state"]?.stringValue == "working")
        await d.waitUntilIdle()
        #expect(runs.all.map(\.url) == [Self.url])
    }

    @Test @MainActor func mcpStartWorkDispatches() async throws {
        let root = devRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let runs = Runs()
        let d = dispatcher(runs)
        let (router, _, _) = harness(devRoot: root, dispatcher: d)
        let caller = MCPCaller(kind: .oauth, credentialID: UUID(), tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd1234")
        let origin = MCPWriteOrigin(caller: caller, tool: "start_work")

        let resp = await call(router, "work-on-issue", [
            "url": .string(Self.url + "#top"), "mcp_origin": origin.json,
        ])
        #expect(resp.error == nil, "\(resp.error?.message ?? "")")
        #expect(resp.result?["status"] == .string("dispatched"))
        #expect(resp.result?["url"] == .string(Self.url))
        await d.waitUntilIdle()
        #expect(runs.all.map(\.url) == [Self.url])
    }

    /// `list-dispatch-log` serves the persisted log, the Dispatch log page's.
    @Test @MainActor func listDispatchLogServesThePersistedLog() async throws {
        let root = devRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let log = DispatchLog(directory: URL(fileURLWithPath: root).appendingPathComponent("log"))
        try log.record(DispatchLogEntry(
            at: Date(), url: "https://github.com/corveil/crow/issues/1", origin: DispatchOrigin.auto.rawValue,
            explore: false, status: "ok", sessionID: UUID(), sessionName: "crow-1-fix"))
        func router(_ log: DispatchLog?) -> CommandRouter {
            makeCommandRouter(
                appState: AppState(), store: JSONStore.temporary(), git: GitManager(), devRoot: root, cockpit: nil,
                dispatchLog: log)
        }
        let resp = await call(router(log), "list-dispatch-log")
        #expect(resp.error == nil, "\(resp.error?.message ?? "")")
        #expect(resp.result?["locked"] == nil)
        let entries = try #require(resp.result?["entries"]?.arrayValue)
        #expect(entries.count == 1)
        #expect(entries.first?.objectValue?["origin"] == .string("crow:auto"))
        // A router built without a log says so.
        #expect(await call(router(nil), "list-dispatch-log").error != nil)
    }

    /// The live dispatcher records each finished dispatch in the log it was
    /// given, failures included.
    @Test func theLiveDispatcherRecordsIntoTheLog() async throws {
        let root = devRoot()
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

    /// The live dispatcher reads config.json fresh, and a ticket no workspace
    /// can place comes back as `start-work`'s structured error.
    @Test func liveDispatcherRunsStartWork() async throws {
        let root = devRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let d = await MainActor.run {
            makeLiveDispatcher(
                appState: AppState(), devRoot: root, eventHub: EventHub(), io: StartWorkRPCHandlerTests.offline)
        }
        let outcome = try #require(await d.dispatch(DispatchRequest(url: "https://github.com/acme/api/issues/45", origin: .board)))
        #expect(!outcome.ok)
        #expect(outcome.result["step"] == .string("resolve_workspace"))
        // crow#1806: the default workspace resolves, but with no SessionService
        // (no tmux) no Manager can be made, and the primary is never used instead.
        #expect(outcome.fallbackManager == nil)
        #expect(outcome.noFallbackReason == "the Manager for workspace corveil could not be created")
        #expect(await d.failureNote(for: "https://github.com/acme/api/issues/45")?.step == "resolve_workspace")
    }

    /// crow#1806: a failed dispatch shows on its Ticket board row, and only
    /// while no session is linked to the ticket.
    @Test @MainActor func listTicketsCarriesTheDispatchError() async throws {
        let url = "https://github.com/acme/api/issues/7"
        let appState = AppState()
        appState.assignedIssues = [
            AssignedIssue(
                id: "github:acme/api#7", number: 7, title: "Fix login", state: "open", url: url, repo: "acme/api",
                provider: .github, projectStatus: .backlog),
        ]
        let d = DeterministicDispatcher(io: .init(
            run: { _ in
                [
                    "status": .string("error"), "step": .string("git_worktree_add"),
                    "message": .string("fatal: unexpected"), "partial": .object([:]), "retries": .array([]),
                ]
            },
            sessionName: { _ in nil }, notify: { _, _, _ in }, log: { _ in }))
        _ = await d.dispatch(DispatchRequest(url: url, origin: .board))
        let tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: .temporary())
        let router = makeCommandRouter(
            appState: appState, store: JSONStore.temporary(), git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil, tracker: tracker, dispatcher: d)

        let resp = await call(router, "list-tickets")
        let row = try #require(resp.result?["issues"]?.arrayValue?.first?.objectValue)
        let error = try #require(row["dispatch_error"]?.objectValue)
        #expect(error["step"] == .string("git_worktree_add"))
        #expect(error["message"] == .string("fatal: unexpected"))
        #expect(error["fallback_manager_id"] == .null)
        #expect(error["no_fallback_reason"]?.stringValue?.isEmpty == false)
    }
}
