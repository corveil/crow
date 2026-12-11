import Foundation
import Testing
@testable import CrowCore

/// The decision-page registry (#1712): `{devRoot}/.claude/pages.json`, what a
/// register records, and what a page waits on. Every test works in its own
/// temp dev root, never the user's (ADR 0012).
@Suite("Page registry")
struct PageRegistryTests {
    private func tempDevRoot(_ label: String) throws -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-1712-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    /// A `decision-page/1` envelope with one item per id, each with the triage buttons.
    private func itemsJSON(title: String = "CI Ticket Triage", ids: [String]) -> String {
        let items = ids.map {
            """
            {"id": "\($0)", "title": "Item \($0)", "summary": null, "recommend": null, "risk": null,
             "choices": [{"value": "go", "label": "Kick off", "hint": null},
                         {"value": "later", "label": "Later", "hint": null},
                         {"value": "drop", "label": "Drop", "hint": null}],
             "evidence": [], "url": null, "group": null}
            """
        }
        return """
            {"contract": "decision-page/1", "surface": "crow-triage", "title": "\(title)",
             "run_id": "acme-ci", "run_at": "2026-12-11T09:00:00Z", "page_url": null,
             "items": [\(items.joined(separator: ","))]}
            """
    }

    private let url = "https://claude.ai/artifact/Ex4mpleTr1age"
    private let t0 = Date(timeIntervalSince1970: 1_797_000_000)

    // MARK: - Register, re-register, list

    @Test func theRegistryLivesInTheDevRootsClaudeFolder() {
        #expect(PageRegistry.path(devRoot: "/dev") == "/dev/.claude/pages.json")
    }

    @Test func registerRecordsAPageAndListReadsItBack() throws {
        let devRoot = try tempDevRoot("register")
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let registry = PageRegistry(devRoot: devRoot)
        #expect(try registry.pages().isEmpty)

        let session = UUID()
        let result = try registry.register(
            PageRegistration(
                url: url, surface: "crow-triage", items: "\(devRoot)/.claude/triage/ci/published/items.json",
                decisions: "\(devRoot)/.claude/triage/ci/raw/decisions",
                session: session.uuidString.lowercased()),
            now: t0)
        #expect(result.created)
        #expect(result.page.session == session.uuidString)
        #expect(result.page.registeredAt == t0)
        #expect(result.page.lastRun == t0)

        let pages = try PageRegistry(devRoot: devRoot).pages()
        #expect(pages == [result.page])
        let raw = try String(contentsOfFile: PageRegistry.path(devRoot: devRoot), encoding: .utf8)
        #expect(raw.contains("\"last_run\""))
        #expect(raw.contains("\"registered_at\""))
        #expect(raw.contains("\"version\" : 1"))
    }

    @Test func reRegisteringTheSameURLUpdatesItInPlace() throws {
        let devRoot = try tempDevRoot("reregister")
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let registry = PageRegistry(devRoot: devRoot)
        let other = "https://claude.ai/artifact/0therPage"
        let session = UUID().uuidString
        try registry.register(
            PageRegistration(url: url, surface: "crow-triage", items: "/a/items.json",
                             decisions: "/a/raw/decisions", session: session, title: "Old"),
            now: t0)
        try registry.register(PageRegistration(url: other, surface: "crow-backlog-brief"), now: t0)

        let later = t0.addingTimeInterval(3600)
        let result = try registry.register(
            PageRegistration(url: "  \(url)\n", surface: "crow-triage", items: "/b/items.json"), now: later)
        #expect(!result.created)

        let pages = try registry.pages()
        #expect(pages.count == 2)
        #expect(pages.map(\.url) == [url, other], "an update keeps the page where it was")
        let page = pages[0]
        #expect(page.items == "/b/items.json", "a flag that is passed replaces")
        #expect(page.decisions == "/a/raw/decisions", "a flag that is left out keeps what was stored")
        #expect(page.session == session)
        #expect(page.title == "Old")
        #expect(page.registeredAt == t0)
        #expect(page.lastRun == later)
    }

    @Test func removeDropsOnlyThatPage() throws {
        let devRoot = try tempDevRoot("remove")
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let registry = PageRegistry(devRoot: devRoot)
        let other = "https://claude.ai/artifact/0therPage"
        try registry.register(PageRegistration(url: url, surface: "crow-triage"), now: t0)
        try registry.register(PageRegistration(url: other, surface: "crow-triage"), now: t0)

        #expect(try registry.remove(url: url)?.url == url)
        #expect(try registry.remove(url: url) == nil)
        #expect(try registry.pages().map(\.url) == [other])
    }

    @Test func aCorruptRegistryIsReportedAndNeverOverwritten() throws {
        let devRoot = try tempDevRoot("corrupt")
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let path = PageRegistry.path(devRoot: devRoot)
        try write("{not json", to: path)
        let registry = PageRegistry(devRoot: devRoot)

        #expect(throws: PageRegistryError.self) { try registry.pages() }
        #expect(throws: PageRegistryError.self) {
            try registry.register(PageRegistration(url: url, surface: "crow-triage"))
        }
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "{not json")
    }

    @Test func concurrentRegistersKeepEveryPage() async throws {
        let devRoot = try tempDevRoot("concurrent")
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        await withTaskGroup(of: Void.self) { group in
            for n in 0..<20 {
                group.addTask {
                    _ = try? PageRegistry(devRoot: devRoot).register(
                        PageRegistration(url: "https://claude.ai/artifact/p\(n)", surface: "crow-triage"))
                }
            }
        }
        #expect(try PageRegistry(devRoot: devRoot).pages().count == 20)
    }

    // MARK: - Validation

    @Test(arguments: [
        PageRegistration(url: "claude.ai/artifact/x", surface: "crow-triage"),
        PageRegistration(url: "ftp://claude.ai/x", surface: "crow-triage"),
        PageRegistration(url: "https://claude.ai/a b", surface: "crow-triage"),
        PageRegistration(url: "", surface: "crow-triage"),
        PageRegistration(url: "https://claude.ai/x", surface: "Crow Triage"),
        PageRegistration(url: "https://claude.ai/x", surface: "-triage"),
        PageRegistration(url: "https://claude.ai/x", surface: ""),
        PageRegistration(url: "https://claude.ai/x", surface: "crow-triage", items: "published/items.json"),
        PageRegistration(url: "https://claude.ai/x", surface: "crow-triage", decisions: "raw/decisions"),
        PageRegistration(url: "https://claude.ai/x", surface: "crow-triage", session: "manager-2"),
        PageRegistration(url: "https://claude.ai/x", surface: "crow-triage", title: "   "),
    ])
    func registerRejects(_ registration: PageRegistration) {
        #expect(throws: PageRegistryError.self) { try PageRegistry.validated(registration) }
    }

    @Test func validationTrimsAndStandardizes() throws {
        let clean = try PageRegistry.validated(PageRegistration(
            url: " https://claude.ai/artifact/x ", surface: " crow-triage ",
            items: "/dev/.claude/triage/../triage/ci/published/items.json",
            title: "CI\ttriage\n"))
        #expect(clean.url == "https://claude.ai/artifact/x")
        #expect(clean.surface == "crow-triage")
        #expect(clean.items == "/dev/.claude/triage/ci/published/items.json")
        #expect(clean.title == "CI triage")
    }

    // MARK: - What is waiting

    @Test func aPageWithNoDecisionsReadWaitsOnEveryItem() throws {
        let devRoot = try tempDevRoot("noread")
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let items = "\(devRoot)/published/items.json"
        try write(itemsJSON(ids: ["1", "2", "8-alt"]), to: items)
        let page = RegisteredPage(
            url: url, surface: "crow-triage", items: items, decisions: "\(devRoot)/raw/decisions",
            registeredAt: t0, lastRun: t0)

        let summary = DecisionPageStatus.summarize(page)
        #expect(summary.title == "CI Ticket Triage")
        #expect(summary.runID == "acme-ci")
        #expect(summary.runAt == "2026-12-11T09:00:00Z")
        #expect(summary.itemCount == 3)
        #expect(summary.waiting == 3)
        #expect(summary.waitingIDs == ["1", "2", "8-alt"])
        #expect(summary.decisionsAt == nil)
        #expect(summary.problem == nil)
    }

    @Test func aDecisionOrANoteTakesAnItemOffTheWaitingList() throws {
        let devRoot = try tempDevRoot("read")
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let items = "\(devRoot)/published/items.json"
        try write(itemsJSON(ids: ["1", "2", "3", "4", "5", "6"]), to: items)
        let raw = "\(devRoot)/raw/decisions"
        try write(#"{"status": "go", "note": "", "by": "u_1", "at": "2026-12-11T10:00:00Z"}"#, to: "\(raw)/1.json")
        try write(#"{"status": null, "note": "Ask finance first", "by": "u_1"}"#, to: "\(raw)/2.json")
        try write(#"{"status": null, "note": "   ", "by": "u_1"}"#, to: "\(raw)/3.json")
        try write(#"{"status": "ship", "note": ""}"#, to: "\(raw)/4.json")
        try write("{broken", to: "\(raw)/5.json")
        // Wrapped as the inline list returns it.
        try write(#"{"id": "6", "data": {"status": "drop"}, "version": 3}"#, to: "\(raw)/6.json")
        // A doc from an earlier round or another surface's own doc.
        try write(#"{"status": "go"}"#, to: "\(raw)/r20261026-general.json")

        let summary = DecisionPageStatus.summarize(RegisteredPage(
            url: url, surface: "crow-triage", items: items, decisions: raw, registeredAt: t0, lastRun: t0))
        #expect(summary.itemCount == 6)
        // 3: a blank note; 4: a status the item doesn't offer; 5: unreadable.
        #expect(summary.waitingIDs == ["3", "4", "5"])
        #expect(summary.waiting == 3)
        #expect(summary.decisionsAt != nil)
    }

    @Test(arguments: [
        // An array of docs.
        #"[{"id": "1", "status": "go"}, {"id": "2", "data": {"note": "why?"}}]"#,
        // An {id: doc} map.
        #"{"1": {"status": "later"}, "2": {"note": "why?"}}"#,
        // The inline list output, one {id, data, version} per line.
        "{\"id\": \"1\", \"data\": {\"status\": \"go\"}, \"version\": 1}\n{\"id\": \"2\", \"data\": {\"note\": \"why?\"}, \"version\": 2}\n",
    ])
    func aDecisionsFileIsReadInEveryForm(_ contents: String) throws {
        let devRoot = try tempDevRoot("file")
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let items = "\(devRoot)/published/items.json"
        try write(itemsJSON(ids: ["1", "2", "3"]), to: items)
        let file = "\(devRoot)/decisions.json"
        try write(contents, to: file)

        let summary = DecisionPageStatus.summarize(RegisteredPage(
            url: url, surface: "crow-triage", items: items, decisions: file, registeredAt: t0, lastRun: t0))
        #expect(summary.waitingIDs == ["3"])
    }

    @Test func anItemWithNoChoicesIsDecidedByAnyStatus() {
        let item = DecisionPageItems.Item(id: "a", title: nil, choices: [])
        #expect(!DecisionPageStatus.isWaiting(item, doc: ["status": "anything"]))
        #expect(DecisionPageStatus.isWaiting(item, doc: ["status": ""]))
        #expect(DecisionPageStatus.isWaiting(item, doc: ["status": NSNull()]))
        #expect(DecisionPageStatus.isWaiting(item, doc: nil))
    }

    @Test func aPageWithNoItemsFileHasNoCountsAndNoProblem() {
        let summary = DecisionPageStatus.summarize(RegisteredPage(
            url: url, surface: "crow-release-review", title: "Release v1.4", registeredAt: t0, lastRun: t0))
        #expect(summary.title == "Release v1.4")
        #expect(summary.itemCount == nil)
        #expect(summary.waiting == nil)
        #expect(summary.problem == nil)
    }

    @Test func aMissingOrForeignItemsFileIsAProblemNotACrash() throws {
        let devRoot = try tempDevRoot("problem")
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let missing = DecisionPageStatus.summarize(RegisteredPage(
            url: url, surface: "crow-triage", items: "\(devRoot)/gone.json", title: "Kept",
            registeredAt: t0, lastRun: t0))
        #expect(missing.waiting == nil)
        #expect(missing.title == "Kept")
        #expect(missing.problem?.contains("not found") == true)

        // The triage skill's own input, not its published envelope.
        let input = "\(devRoot)/items.json"
        try write(#"{"title": "CI", "items": [{"id": "1"}]}"#, to: input)
        #expect(throws: PageRegistryError.self) { try DecisionPageStatus.loadItems(path: input) }
        let foreign = DecisionPageStatus.summarize(RegisteredPage(
            url: url, surface: "crow-triage", items: input, registeredAt: t0, lastRun: t0))
        #expect(foreign.problem?.contains("contract") == true)

        let future = "\(devRoot)/v2.json"
        try write(#"{"contract": "decision-page/2", "items": []}"#, to: future)
        #expect(throws: PageRegistryError.self) { try DecisionPageStatus.loadItems(path: future) }
    }

    // MARK: - One page's items (CROW-1716)

    private func object(_ data: Data?) throws -> [String: Any] {
        let bytes = try #require(data)
        let parsed = try JSONSerialization.jsonObject(with: bytes)
        return try #require(parsed as? [String: Any])
    }

    @Test func detailListsEveryItemWithItsDecisionFromTheSameRead() throws {
        let devRoot = try tempDevRoot("detail")
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let itemsPath = "\(devRoot)/.claude/triage/ci/published/items.json"
        let decisions = "\(devRoot)/.claude/triage/ci/raw/decisions"
        // A field this Crow doesn't know rides along in `item`.
        try write(itemsJSON(ids: ["7", "8", "9"]).replacingOccurrences(
            of: #""group": null}"#, with: #""group": null, "later_field": [1, 2]}"#), to: itemsPath)
        try write(#"{"status": "go", "note": "Ping the team.", "by": "u_1", "at": "2026-12-11T10:00:00Z", "ticket": "https://github.com/acme/api/issues/622"}"#,
                  to: "\(decisions)/7.json")
        try write(#"{"status": null, "note": "  ", "by": "u_1", "at": "2026-12-11T10:01:00Z"}"#,
                  to: "\(decisions)/8.json")
        let page = RegisteredPage(
            url: url, surface: "crow-triage", items: itemsPath, decisions: decisions,
            registeredAt: t0, lastRun: t0)

        let detail = DecisionPageStatus.detail(page)
        #expect(detail.summary == DecisionPageStatus.summarize(page))
        #expect(detail.summary.waitingIDs == ["8", "9"])
        let items = try #require(detail.items)
        #expect(items.map(\.id) == ["7", "8", "9"])
        #expect(items.map(\.waiting) == [false, true, true])
        #expect(items[2].decision == nil, "no doc for 9")

        let seven = try object(items[0].item)
        #expect(seven["title"] as? String == "Item 7")
        #expect((seven["choices"] as? [Any])?.count == 3)
        #expect(seven["later_field"] as? [Int] == [1, 2])
        let decided = try object(items[0].decision)
        #expect(decided["status"] as? String == "go")
        #expect(decided["ticket"] as? String == "https://github.com/acme/api/issues/622")
        #expect(try object(items[1].decision)["note"] as? String == "  ")
    }

    @Test func detailOfAPageWithNoReadableItemsHasNoItems() throws {
        let devRoot = try tempDevRoot("detail-none")
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let bare = DecisionPageStatus.detail(RegisteredPage(
            url: url, surface: "crow-release-review", title: "Release v1.4", registeredAt: t0, lastRun: t0))
        #expect(bare.items == nil)
        #expect(bare.summary.title == "Release v1.4")
        #expect(bare.summary.problem == nil)

        let gone = DecisionPageStatus.detail(RegisteredPage(
            url: url, surface: "crow-triage", items: "\(devRoot)/gone.json", registeredAt: t0, lastRun: t0))
        #expect(gone.items == nil)
        #expect(gone.summary.problem?.contains("not found") == true)

        // An empty page is not the same as an unreadable one.
        let empty = "\(devRoot)/empty.json"
        try write(itemsJSON(ids: []), to: empty)
        let none = DecisionPageStatus.detail(RegisteredPage(
            url: url, surface: "crow-triage", items: empty, registeredAt: t0, lastRun: t0))
        #expect(none.items == [])
        #expect(none.summary.waiting == 0)
    }
}
