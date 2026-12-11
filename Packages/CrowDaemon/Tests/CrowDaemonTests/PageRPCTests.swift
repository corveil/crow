import Foundation
import Testing
import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
import CrowEngine
@testable import CrowDaemon

/// CROW-1712: the `page-*` RPCs behind `crow page`, against a temp dev root,
/// never the user's (ADR 0012).
@Suite struct PageRPCTests {
    private func tempDevRoot() -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crowd-pages-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    @MainActor
    private func call(
        _ method: String, _ params: [String: JSONValue] = [:], devRoot: String, appState: AppState = AppState()
    ) async -> JSONRPCResponse {
        await makeCommandRouter(
            appState: appState, store: JSONStore.temporary(), git: GitManager(),
            devRoot: devRoot, cockpit: nil)
            .handle(request: JSONRPCRequest(id: 1, method: method, params: params))
    }

    private let briefItems = """
        {"contract": "decision-page/1", "surface": "crow-backlog-brief", "title": "Backlog Brief",
         "run_id": "r20261211", "run_at": "2026-12-11T09:00:00Z", "page_url": "https://claude.ai/artifact/Br1ef",
         "items": [
           {"id": "r20261211-acme-api-51", "title": "Merge #51", "summary": null, "recommend": null, "risk": null,
            "choices": [{"value": "go", "label": "I'll merge it", "hint": null}], "evidence": [], "url": null, "group": null},
           {"id": "r20261211-acme-web-9", "title": "Close the banner", "summary": null, "recommend": null, "risk": null,
            "choices": [{"value": "drop", "label": "Close", "hint": null}], "evidence": [], "url": null, "group": null}
         ]}
        """

    @Test @MainActor func registerListReRegisterAndRemove() async throws {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let folder = "\(devRoot)/.claude/backlog-brief/acme"
        try write(briefItems, to: "\(folder)/published/items.json")
        let raw = "\(folder)/rounds/r20261211/raw/decisions"

        let appState = AppState()
        let manager = Session(name: "backlog brief", kind: .manager)
        appState.sessions.append(manager)

        let url = "https://claude.ai/artifact/Br1ef"
        let registered = await call("page-register", [
            "surface": .string("crow-backlog-brief"), "url": .string(url),
            "items": .string("\(folder)/published/items.json"), "decisions": .string(raw),
            "session": .string(manager.id.uuidString),
        ], devRoot: devRoot, appState: appState)
        #expect(registered.error == nil)
        #expect(registered.result?["created"] == .bool(true))
        #expect(registered.result?["registry"] == .string("\(devRoot)/.claude/pages.json"))
        let page = registered.result?["page"]?.objectValue
        #expect(page?["title"] == .string("Backlog Brief"))
        #expect(page?["session_name"] == .string("backlog brief"))
        #expect(page?["item_count"] == .int(2))
        #expect(page?["waiting"] == .int(2), "nothing read yet: every card waits")
        #expect(page?["decisions_at"] == .null)

        // The operator decides one card; the skill's read-back lands in the
        // registered folder, and the next list counts it with no new register.
        try write(#"{"status": "go", "note": "", "by": "u_1", "at": "2026-12-11T10:00:00Z"}"#,
                  to: "\(raw)/r20261211-acme-api-51.json")
        let listed = await call("page-list", devRoot: devRoot, appState: appState)
        let pages = listed.result?["pages"]?.arrayValue ?? []
        #expect(pages.count == 1)
        let row = pages.first?.objectValue
        #expect(row?["surface"] == .string("crow-backlog-brief"))
        #expect(row?["url"] == .string(url))
        #expect(row?["session"] == .string(manager.id.uuidString))
        #expect(row?["waiting"] == .int(1))
        #expect(row?["waiting_ids"] == .array([.string("r20261211-acme-web-9")]))
        #expect(row?["last_run"]?.stringValue != nil)
        #expect(row?["decisions_at"]?.stringValue != nil)
        #expect(row?["run_id"] == .string("r20261211"))

        // The same URL again updates in place.
        let again = await call("page-register", [
            "surface": .string("crow-backlog-brief"), "url": .string(url),
        ], devRoot: devRoot, appState: appState)
        #expect(again.result?["created"] == .bool(false))
        #expect(again.result?["page"]?.objectValue?["items"] == .string("\(folder)/published/items.json"))
        let afterAgain = await call("page-list", devRoot: devRoot)
        #expect(afterAgain.result?["pages"]?.arrayValue?.count == 1)

        let removed = await call("page-remove", ["url": .string(url)], devRoot: devRoot)
        #expect(removed.result?["removed"] == .bool(true))
        let empty = await call("page-list", devRoot: devRoot)
        #expect(empty.result?["pages"] == .array([]))
        let missing = await call("page-remove", ["url": .string(url)], devRoot: devRoot)
        #expect(missing.error?.message.contains("no page is registered") == true)
    }

    @Test @MainActor func listFiltersAndPutsTheNewestRunFirst() async throws {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let registry = PageRegistry(devRoot: devRoot)
        let session = UUID().uuidString
        let t0 = Date(timeIntervalSince1970: 1_797_000_000)
        try registry.register(
            PageRegistration(url: "https://claude.ai/artifact/old", surface: "crow-triage", session: session), now: t0)
        try registry.register(
            PageRegistration(url: "https://claude.ai/artifact/new", surface: "crow-backlog-brief"),
            now: t0.addingTimeInterval(60))
        try registry.register(
            PageRegistration(url: "https://claude.ai/artifact/rel", surface: "crow-release-review", title: "v1.4"),
            now: t0.addingTimeInterval(30))

        func urls(_ resp: JSONRPCResponse) -> [String] {
            (resp.result?["pages"]?.arrayValue ?? []).compactMap { $0.objectValue?["url"]?.stringValue }
        }
        #expect(urls(await call("page-list", devRoot: devRoot)) == [
            "https://claude.ai/artifact/new", "https://claude.ai/artifact/rel", "https://claude.ai/artifact/old",
        ])
        #expect(urls(await call("page-list", ["surface": .string("crow-triage")], devRoot: devRoot))
            == ["https://claude.ai/artifact/old"])
        #expect(urls(await call("page-list", ["session": .string(session.lowercased())], devRoot: devRoot))
            == ["https://claude.ai/artifact/old"])

        let release = (await call("page-list", ["surface": .string("crow-release-review")], devRoot: devRoot))
            .result?["pages"]?.arrayValue?.first?.objectValue
        #expect(release?["title"] == .string("v1.4"))
        #expect(release?["waiting"] == .null, "no items.json: nothing to count")
        #expect(release?["problem"] == .null)
    }

    @Test @MainActor func registerRefusesAFileThatIsNotADecisionPagesItems() async throws {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let input = "\(devRoot)/.claude/triage/ci/items.json"
        try write(#"{"title": "CI", "items": [{"id": "1"}]}"#, to: input)
        let base: [String: JSONValue] = [
            "surface": .string("crow-triage"), "url": .string("https://claude.ai/artifact/x"),
        ]

        let foreign = await call("page-register", base.merging(["items": .string(input)]) { $1 }, devRoot: devRoot)
        #expect(foreign.error?.message.contains("contract") == true)
        let relative = await call(
            "page-register", base.merging(["items": .string("published/items.json")]) { $1 }, devRoot: devRoot)
        #expect(relative.error?.message.contains("absolute") == true)
        let noSurface = await call("page-register", ["url": .string("https://claude.ai/artifact/x")], devRoot: devRoot)
        #expect(noSurface.error?.message == "surface is required")
        #expect(!FileManager.default.fileExists(atPath: PageRegistry.path(devRoot: devRoot)))
    }

    @Test @MainActor func aCorruptRegistryIsAnErrorNotAnEmptyList() async throws {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try write("[]", to: PageRegistry.path(devRoot: devRoot))
        let resp = await call("page-list", devRoot: devRoot)
        #expect(resp.error?.message.contains("not a page registry") == true)
    }

    @Test func registerIsLocalOnlyAndTheRestAreNot() {
        let register = JSONRPCRequest(id: 1, method: "page-register", params: [
            "surface": .string("crow-triage"), "url": .string("https://claude.ai/artifact/x"),
            "items": .string("/etc/hosts"),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: register, devRoot: tempDevRoot())
            == "page-register is local-only")
        #expect(ParityLedger.localOnlyRPCMethods.contains("page-register"))
        for method in ["page-list", "page-get", "page-remove"] {
            #expect(RPCWebSocketHandler.localOnlyDenial(
                for: JSONRPCRequest(id: 1, method: method, params: [:]), devRoot: tempDevRoot()) == nil)
            #expect(!ParityLedger.localOnlyRPCMethods.contains(method))
        }
    }

    // MARK: - page-get and MCP (CROW-1716)

    /// A brief registered by `manager`, with one card decided and acted on.
    @MainActor
    private func decidedBrief(devRoot: String, manager: Session) async throws -> String {
        let folder = "\(devRoot)/.claude/backlog-brief/acme"
        try write(briefItems, to: "\(folder)/published/items.json")
        let raw = "\(folder)/rounds/r20261211/raw/decisions"
        try write(#"{"status": "go", "note": "", "by": "u_1", "at": "2026-12-11T10:00:00Z", "result": "Merged #51"}"#,
                  to: "\(raw)/r20261211-acme-api-51.json")
        let url = "https://claude.ai/artifact/Br1ef"
        try PageRegistry(devRoot: devRoot).register(PageRegistration(
            url: url, surface: "crow-backlog-brief", items: "\(folder)/published/items.json",
            decisions: raw, session: manager.id.uuidString))
        return url
    }

    @Test @MainActor func getReturnsThePageAndEachItemWithItsDecision() async throws {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let appState = AppState()
        let manager = Session(name: "backlog brief", kind: .manager)
        appState.sessions.append(manager)
        let url = try await decidedBrief(devRoot: devRoot, manager: manager)

        let got = await call("page-get", ["url": .string(url)], devRoot: devRoot, appState: appState)
        #expect(got.error == nil)
        let page = got.result?["page"]?.objectValue
        #expect(page?["url"] == .string(url))
        #expect(page?["session_name"] == .string("backlog brief"))
        #expect(page?["waiting"] == .int(1))
        #expect(page?["waiting_ids"] == .array([.string("r20261211-acme-web-9")]))

        let items = (got.result?["items"]?.arrayValue ?? []).compactMap(\.objectValue)
        #expect(items.map { $0["id"] } == [.string("r20261211-acme-api-51"), .string("r20261211-acme-web-9")])
        #expect(items.map { $0["waiting"] } == [.bool(false), .bool(true)])
        #expect(items[0]["item"]?.objectValue?["title"] == .string("Merge #51"))
        #expect(items[0]["item"]?.objectValue?["choices"]?.arrayValue?.first?.objectValue?["label"]
            == .string("I'll merge it"))
        #expect(items[0]["decision"]?.objectValue?["status"] == .string("go"))
        #expect(items[0]["decision"]?.objectValue?["result"] == .string("Merged #51"))
        #expect(items[1]["decision"] == .null)

        // The page `page-get` shows is the row `page-list` shows.
        let listed = await call("page-list", devRoot: devRoot, appState: appState)
        #expect(listed.result?["pages"]?.arrayValue?.first == got.result?["page"])
    }

    @Test @MainActor func getOfAPageWithNoItemsOrNoRegistration() async throws {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let url = "https://claude.ai/artifact/rel"
        try PageRegistry(devRoot: devRoot).register(
            PageRegistration(url: url, surface: "crow-release-review", title: "v1.4"))

        let bare = await call("page-get", ["url": .string(url)], devRoot: devRoot)
        #expect(bare.error == nil)
        #expect(bare.result?["items"] == .null)
        #expect(bare.result?["page"]?.objectValue?["title"] == .string("v1.4"))
        #expect(bare.result?["page"]?.objectValue?["problem"] == .null)

        let unknown = await call("page-get", ["url": .string("https://claude.ai/artifact/none")], devRoot: devRoot)
        #expect(unknown.error?.message == "no page is registered at https://claude.ai/artifact/none")
        let notURL = await call("page-get", ["url": .string("brief")], devRoot: devRoot)
        #expect(notURL.error?.message.contains("http(s) URL") == true)
        let noURL = await call("page-get", devRoot: devRoot)
        #expect(noURL.error?.message == "url is required")
    }

    /// The MCP tools through the real router, as `POST /mcp` calls them: they
    /// see the same waiting counts `crow page list` prints.
    @Test @MainActor func mcpToolsReportTheSameCountsAsPageList() async throws {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let appState = AppState()
        let manager = Session(name: "backlog brief", kind: .manager)
        appState.sessions.append(manager)
        let url = try await decidedBrief(devRoot: devRoot, manager: manager)

        let router = makeCommandRouter(
            appState: appState, store: JSONStore.temporary(), git: GitManager(),
            devRoot: devRoot, cockpit: nil)
        let invoke: MCPInvoke = { method, params in
            let response = await router.handle(request: JSONRPCRequest(id: 0, method: method, params: params))
            if let error = response.error { throw RPCError.applicationError(error.message) }
            return response.result ?? [:]
        }
        let cli = await call("page-list", devRoot: devRoot, appState: appState)
            .result?["pages"]?.arrayValue?.first?.objectValue

        let listed = try await MCPToolCatalog.tool(named: "list_pages", scopes: [.sessionsRead])?
            .run([:], invoke).objectValue
        let row = listed?["pages"]?.arrayValue?.first?.objectValue
        #expect(row?["waiting"] == cli?["waiting"])
        #expect(row?["waiting_ids"] == cli?["waiting_ids"])
        #expect(row?["session_id"] == .string(manager.id.uuidString))
        #expect(row?["session_name"] == .string("backlog brief"))
        #expect(row?["items"] == nil, "a host path never leaves the machine")
        #expect(listed?["waiting_total"] == .int(1))

        let got = try await MCPToolCatalog.tool(named: "get_page", scopes: [.sessionsRead])?
            .run(["url": .string(url), "waiting_only": .bool(true)], invoke).objectValue
        let items = (got?["items"]?.arrayValue ?? []).compactMap(\.objectValue)
        #expect(items.map { $0["id"] } == [.string("r20261211-acme-web-9")])
        #expect(items.first?["title"] == .string("Close the banner"))
        #expect(got?["page"]?.objectValue?["waiting"] == cli?["waiting"])
    }
}
