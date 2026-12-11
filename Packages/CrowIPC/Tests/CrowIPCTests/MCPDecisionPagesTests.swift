import CrowCore
import Foundation
import Testing

@testable import CrowIPC

/// Answers each daemon method from a table and records every call.
private final class PageInvoke: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(String, [String: JSONValue])] = []
    let replies: [String: [String: JSONValue]]

    init(_ replies: [String: [String: JSONValue]]) { self.replies = replies }

    var calls: [(String, [String: JSONValue])] { lock.withLock { _calls } }

    var invoke: MCPInvoke {
        { [self] method, params in
            lock.withLock { _calls.append((method, params)) }
            return replies[method] ?? [:]
        }
    }
}

@Suite("MCP list_pages and get_page (CROW-1716)")
struct MCPDecisionPagesTests {
    // Synthetic ids, URLs and paths only.
    static let managerID = "6F1C2B0A-3D4E-4F5A-8B9C-0D1E2F3A4B5C"
    static let triageURL = "https://claude.ai/artifact/Ex4mpleTr1age"
    static let releaseURL = "https://claude.ai/artifact/Re1ease"

    /// A `page-list` row as crowd builds it (`PageRPC.pageJSON`).
    static func pageRow(
        url: String = triageURL, surface: String = "crow-triage", title: String = "CI Ticket Triage",
        itemCount: JSONValue = .int(3), waitingIDs: [String] = ["8", "9"], problem: JSONValue = .null
    ) -> JSONValue {
        .object([
            "url": .string(url),
            "surface": .string(surface),
            "title": .string(title),
            "last_run": .string("2026-12-11T15:02:11Z"),
            "registered_at": .string("2026-12-10T09:00:00Z"),
            "session": .string(managerID),
            "session_name": .string("ci triage"),
            "items": .string("/Users/example/dev/.claude/triage/ci/published/items.json"),
            "decisions": .string("/Users/example/dev/.claude/triage/ci/raw/decisions"),
            "run_id": .string("acme-ci"),
            "run_at": .string("2026-12-11T09:00:00Z"),
            "item_count": itemCount,
            "waiting": itemCount == .null ? .null : .int(waitingIDs.count),
            "waiting_ids": .array(waitingIDs.map(JSONValue.string)),
            "decisions_at": .string("2026-12-11T10:41:07Z"),
            "problem": problem,
        ])
    }

    static func item(_ id: String, title: String, extra: [String: JSONValue] = [:]) -> JSONValue {
        .object([
            "id": .string(id),
            "title": .string(title),
            "summary": .string("What \(id) is about."),
            "recommend": .object(["choice": .string("go"), "text": .string("Do"), "why": .null]),
            "risk": .object(["level": .string("low"), "text": .null]),
            "choices": .array([
                .object(["value": .string("go"), "label": .string("Kick off"), "hint": .null]),
                .object(["value": .string("drop"), "label": .string("Drop"), "hint": .null]),
            ]),
            "evidence": .array([.string("Seen in `/crow-triage` run (measured).")]),
            "url": .string("https://github.com/acme/api/issues/\(id)"),
            "group": .string("s1"),
        ].merging(extra) { $1 })
    }

    /// `page-get`'s answer for the triage page: 7 decided and acted on, 8 and
    /// 9 waiting.
    static var triageDetail: [String: JSONValue] {
        [
            "page": pageRow(),
            "items": .array([
                .object([
                    "id": .string("7"), "waiting": .bool(false),
                    "item": item("7", title: "Fix the stale `latest` tag", extra: ["skill_only": .string("x")]),
                    "decision": .object([
                        "status": .string("go"), "note": .string("Also notify someone."),
                        "by": .string("u_01HZX4Q7K2M9"), "at": .string("2026-10-12T10:41:07Z"),
                        "ticket": .string("https://github.com/acme/api/issues/622"),
                        "corveil": .object(["id": .string("9b2f6c1e")]),
                        "viewer_junk": .string("ignored"),
                    ]),
                ]),
                .object(["id": .string("8"), "waiting": .bool(true), "item": item("8", title: "Pin the base image"),
                         "decision": .object(["status": .null, "note": .string(""), "by": .string("u_2"),
                                              "at": .string("2026-10-12T10:42:00Z")])]),
                .object(["id": .string("9"), "waiting": .bool(true), "item": item("9", title: "Drop the cron"),
                         "decision": .null]),
            ]),
        ]
    }

    /// Every string anywhere in `value`.
    private func strings(in value: JSONValue) -> [String] {
        switch value {
        case .string(let s): return [s]
        case .array(let items): return items.flatMap(strings(in:))
        case .object(let fields): return fields.values.flatMap(strings(in:))
        default: return []
        }
    }

    private func run(_ tool: MCPTool, _ arguments: [String: JSONValue], _ table: PageInvoke) async throws
        -> [String: JSONValue]
    {
        try #require(try await tool.run(arguments, table.invoke).objectValue)
    }

    // MARK: - Catalog

    @Test("Both tools are reads under sessions:read, over page-list and page-get")
    func scopeAndBacking() {
        #expect(MCPToolCatalog.listPages.scope == .sessionsRead)
        #expect(MCPToolCatalog.getPage.scope == .sessionsRead)
        #expect(MCPToolCatalog.listPages.backingMethods == ["page-list"])
        #expect(MCPToolCatalog.getPage.backingMethods == ["page-get"])
        let names = MCPToolCatalog.tools(for: [.sessionsRead]).map(\.name)
        #expect(names.contains("list_pages") && names.contains("get_page"))
        #expect(!MCPToolCatalog.tools(for: [.boardRead, .todosRead, .transcriptsRead]).map(\.name)
            .contains("list_pages"))
        for method in ["page-list", "page-get"] {
            let entry = ParityLedger.rpcMethods.first { $0.method == method }
            #expect(entry?.isWrite == false)
            #expect(entry?.mcp == .read(scope: .sessionsRead))
        }
    }

    // MARK: - list_pages

    @Test("list_pages returns each page's surface, URL, last run, owner and waiting count, and no host path")
    func listPages() async throws {
        let table = PageInvoke(["page-list": [
            "pages": .array([
                Self.pageRow(),
                Self.pageRow(url: Self.releaseURL, surface: "crow-release-review", title: "Release v1.4",
                             itemCount: .null, waitingIDs: []),
            ]),
            "registry": .string("/Users/example/dev/.claude/pages.json"),
        ]])
        let result = try await run(MCPToolCatalog.listPages, [:], table)
        #expect(table.calls.map(\.0) == ["page-list"])
        #expect(table.calls.first?.1 == [:])

        let pages = try #require(result["pages"]?.arrayValue).compactMap(\.objectValue)
        #expect(pages.count == 2)
        let triage = pages[0]
        #expect(triage["url"] == .string(Self.triageURL))
        #expect(triage["surface"] == .string("crow-triage"))
        #expect(triage["last_run"] == .string("2026-12-11T15:02:11Z"))
        #expect(triage["session_id"] == .string(Self.managerID))
        #expect(triage["session_name"] == .string("ci triage"))
        #expect(triage["waiting"] == .int(2))
        #expect(triage["waiting_ids"] == .array([.string("8"), .string("9")]))
        #expect(triage["item_count"] == .int(3))
        #expect(triage["decisions_at"] == .string("2026-12-11T10:41:07Z"))
        #expect(triage["session"] == nil && triage["items"] == nil && triage["decisions"] == nil)

        let release = pages[1]
        #expect(release["waiting"] == .null)
        #expect(release["item_count"] == .null)
        #expect(release["problem"] == .null)

        #expect(result["returned"] == .int(2))
        #expect(result["total_matching"] == .int(2))
        #expect(result["waiting_total"] == .int(2))
        #expect(result["registry"] == nil)
        #expect(!strings(in: .object(result)).contains { $0.contains("/Users/") })
    }

    @Test("list_pages passes surface and session_id to page-list, and filters to pages that wait")
    func listPagesFilters() async throws {
        let table = PageInvoke(["page-list": [
            "pages": .array([
                Self.pageRow(waitingIDs: []),
                Self.pageRow(url: Self.releaseURL, waitingIDs: ["a"]),
                Self.pageRow(url: "https://claude.ai/artifact/none", itemCount: .null, waitingIDs: []),
            ]),
        ]])
        let result = try await run(MCPToolCatalog.listPages, [
            "surface": .string("crow-triage"),
            "session_id": .string(Self.managerID.lowercased()),
            "waiting_only": .bool(true),
        ], table)
        #expect(table.calls.first?.1 == [
            "surface": .string("crow-triage"), "session": .string(Self.managerID),
        ])
        let urls = (result["pages"]?.arrayValue ?? []).compactMap { $0.objectValue?["url"] }
        #expect(urls == [.string(Self.releaseURL)])
        #expect(result["waiting_total"] == .int(1))

        let limited = try await run(MCPToolCatalog.listPages, ["limit": .int(1)], table)
        #expect(limited["returned"] == .int(1))
        #expect(limited["total_matching"] == .int(3))
    }

    @Test("list_pages refuses a bad surface or session_id before calling crowd")
    func listPagesBadArguments() async {
        for arguments: [String: JSONValue] in [
            ["surface": .string("Crow Triage")],
            ["surface": .int(1)],
            ["session_id": .string("ci triage")],
            ["limit": .int(0)],
        ] {
            let table = PageInvoke([:])
            await #expect(throws: MCPToolInputError.self) {
                _ = try await MCPToolCatalog.listPages.run(arguments, table.invoke)
            }
            #expect(table.calls.isEmpty)
        }
    }

    @Test("A page's problem is passed on with its paths redacted")
    func problemIsRedacted() {
        let row = MCPToolCatalog.pageRow(Self.pageRow(
            itemCount: .null, waitingIDs: [],
            problem: .string("items file not found: /Users/example/dev/.claude/triage/ci/published/items.json"))
            .objectValue ?? [:])
        #expect(row["problem"] == .string("items file not found: <path>"))
    }

    /// Each problem `DecisionPageStatus` reports for an `items.json` it can't
    /// use, made from a real file in a temp dev root (ADR 0012), and the reason
    /// that must survive the redaction. Most of them start with the path.
    @Test("Every items.json problem keeps its reason once its path is redacted")
    func everyProblemKeepsItsReason() throws {
        let devRoot = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-1716-problems-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: devRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: devRoot) }

        let cases: [(name: String, contents: String?, reason: String)] = [
            ("gone", nil, "items file not found"),
            ("array", "[]", "is not a JSON object"),
            ("no-contract", #"{"items": []}"#, "has no `contract`; it isn't a decision page's items.json"),
            ("future", #"{"contract": "decision-page/2", "items": []}"#,
             "is contract decision-page/2; this Crow reads decision-page/1"),
            ("no-items", #"{"contract": "decision-page/1"}"#, "has no `items` array"),
            ("no-id", #"{"contract": "decision-page/1", "items": [{"title": "x"}]}"#, "item 0 has no string `id`"),
        ]
        for entry in cases {
            let path = "\(devRoot)/.claude/triage/\(entry.name)/published/items.json"
            if let contents = entry.contents {
                try FileManager.default.createDirectory(
                    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
            }
            try checkProblem(path: path, devRoot: devRoot, reason: entry.reason)
        }

        // Not a regular file: read as unreadable, never opened.
        let device = "\(devRoot)/device-items.json"
        try FileManager.default.createSymbolicLink(atPath: device, withDestinationPath: "/dev/null")
        try checkProblem(path: device, devRoot: devRoot, reason: "items file is unreadable or larger than 8 MiB")
    }

    private func checkProblem(path: String, devRoot: String, reason: String) throws {
        let page = RegisteredPage(
            url: Self.triageURL, surface: "crow-triage", items: path, decisions: "\(devRoot)/raw/decisions",
            registeredAt: Date(), lastRun: Date())
        let problem = try #require(DecisionPageStatus.summarize(page).problem, "\(path) has a problem")
        #expect(problem.contains(path), "the message names the file: \(problem)")
        var listed = Self.pageRow(itemCount: .null, waitingIDs: [], problem: .string(problem)).objectValue ?? [:]
        listed["items"] = .string(path)
        listed["decisions"] = .string("\(devRoot)/raw/decisions")
        let redacted = try #require(MCPToolCatalog.pageRow(listed)["problem"]?.stringValue)
        #expect(redacted.contains(reason), "\(redacted) keeps \"\(reason)\"")
        #expect(redacted.contains("<path>"))
        #expect(!redacted.contains(devRoot), "\(redacted) still names the dev root")
    }

    @Test("A long waiting list is cut and marked")
    func waitingIDsAreCapped() {
        let ids = (1...80).map { "item-\($0)" }
        let row = MCPToolCatalog.pageRow(Self.pageRow(itemCount: .int(80), waitingIDs: ids).objectValue ?? [:])
        #expect(row["waiting"] == .int(80))
        #expect(row["waiting_ids"]?.arrayValue?.count == MCPToolCatalog.maxWaitingIDs)
        #expect(row["waiting_ids_truncated"] == .bool(true))
        #expect(row["truncated"] == nil, "no string was cut")
        #expect(MCPToolCatalog.pageRow(Self.pageRow().objectValue ?? [:])["waiting_ids_truncated"] == nil)
    }

    @Test("A row's ids, title and other strings are capped, and the row says so")
    func rowStringsAreCapped() {
        let longID = String(repeating: "x", count: 500)
        let longTitle = String(repeating: "t", count: 1_000)
        var page = Self.pageRow(title: longTitle, waitingIDs: [longID, "8"]).objectValue ?? [:]
        page["run_id"] = .string(String(repeating: "r", count: 9_000))
        let row = MCPToolCatalog.pageRow(page)
        #expect(row["waiting_ids"]?.arrayValue?.first?.stringValue?.count == MCPToolCatalog.maxPageIDChars)
        #expect(row["waiting_ids"]?.arrayValue?.last == .string("8"))
        #expect(row["title"]?.stringValue?.count == MCPToolCatalog.maxPageTitleChars)
        #expect(row["run_id"]?.stringValue?.count == MCPToolCatalog.maxPageTextChars)
        #expect(row["url"] == .string(Self.triageURL))
        #expect(row["truncated"] == .bool(true))
        #expect(MCPToolCatalog.pageRow(Self.pageRow().objectValue ?? [:])["truncated"] == nil)
    }

    @Test("sessions:read says on the consent page that it reads decision pages")
    func consentTextNamesDecisionPages() {
        let text = MCPOAuthConsentPage.describe(.sessionsRead)
        #expect(text.contains("decision pages"))
        #expect(text.contains("note"))
    }

    // MARK: - get_page

    @Test("get_page returns each item with its decision state, in page order")
    func getPage() async throws {
        let table = PageInvoke(["page-get": Self.triageDetail])
        let result = try await run(MCPToolCatalog.getPage, ["url": .string(Self.triageURL)], table)
        #expect(table.calls.map(\.0) == ["page-get"])
        #expect(table.calls.first?.1 == ["url": .string(Self.triageURL)])

        let page = try #require(result["page"]?.objectValue)
        #expect(page["url"] == .string(Self.triageURL))
        #expect(page["session_id"] == .string(Self.managerID))
        #expect(page["waiting"] == .int(2))
        #expect(page["items"] == nil)

        let items = try #require(result["items"]?.arrayValue).compactMap(\.objectValue)
        #expect(items.map { $0["id"] } == [.string("7"), .string("8"), .string("9")])
        #expect(items.map { $0["waiting"] } == [.bool(false), .bool(true), .bool(true)])

        let seven = items[0]
        #expect(seven["title"] == .string("Fix the stale `latest` tag"))
        #expect(seven["recommend"]?.objectValue?["choice"] == .string("go"))
        #expect(seven["choices"]?.arrayValue?.count == 2)
        #expect(seven["evidence"] == .array([.string("Seen in `/crow-triage` run (measured).")]),
                "item text is what the page shows; it is not path-redacted")
        #expect(seven["skill_only"] == nil, "only the contract's item fields pass")
        let decision = try #require(seven["decision"]?.objectValue)
        #expect(decision["status"] == .string("go"))
        #expect(decision["note"] == .string("Also notify someone."))
        #expect(decision["by"] == .string("u_01HZX4Q7K2M9"))
        #expect(decision["ticket"] == .string("https://github.com/acme/api/issues/622"))
        #expect(decision["corveil"] == nil && decision["viewer_junk"] == nil)
        #expect(seven["truncated"] == nil)

        #expect(items[1]["decision"]?.objectValue?["status"] == .null)
        #expect(items[2]["decision"] == .null)
        #expect(result["returned"] == .int(3))
        #expect(result["total_matching"] == .int(3))
        #expect(result["next_offset"] == .null)
        #expect(!strings(in: .object(result)).contains { $0.contains("/Users/") })
    }

    @Test("get_page's waiting_only and limit narrow the items, not the page")
    func getPageFilters() async throws {
        let table = PageInvoke(["page-get": Self.triageDetail])
        let waiting = try await run(MCPToolCatalog.getPage, [
            "url": .string(Self.triageURL), "waiting_only": .bool(true), "limit": .int(1),
        ], table)
        #expect((waiting["items"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"] } == [.string("8")])
        #expect(waiting["returned"] == .int(1))
        #expect(waiting["total_matching"] == .int(2))
        #expect(waiting["page"]?.objectValue?["item_count"] == .int(3))
    }

    @Test("A page with no local items.json has null items and says so")
    func getPageWithNoLocalItems() async throws {
        let bare = PageInvoke(["page-get": [
            "page": Self.pageRow(url: Self.releaseURL, surface: "crow-release-review", title: "Release v1.4",
                                 itemCount: .null, waitingIDs: []),
            "items": .null,
        ]])
        let result = try await run(MCPToolCatalog.getPage, ["url": .string(Self.releaseURL)], bare)
        #expect(result["items"] == .null)
        #expect(result["returned"] == .int(0))
        #expect(result["page"]?.objectValue?["title"] == .string("Release v1.4"))
        #expect(result["page"]?.objectValue?["waiting"] == .null)
        #expect(result["note"]?.stringValue?.contains("no items.json") == true)

        let broken = PageInvoke(["page-get": [
            "page": Self.pageRow(itemCount: .null, waitingIDs: [],
                                 problem: .string("items file not found: /Users/example/items.json")),
            "items": .null,
        ]])
        let unreadable = try await run(MCPToolCatalog.getPage, ["url": .string(Self.triageURL)], broken)
        #expect(unreadable["items"] == .null)
        #expect(unreadable["page"]?.objectValue?["problem"] == .string("items file not found: <path>"))
        #expect(unreadable["note"]?.stringValue?.contains("problem says why") == true)
    }

    @Test("An empty page lists no items rather than null")
    func getPageEmpty() async throws {
        let table = PageInvoke(["page-get": ["page": Self.pageRow(itemCount: .int(0), waitingIDs: []), "items": .array([])]])
        let result = try await run(MCPToolCatalog.getPage, ["url": .string(Self.triageURL)], table)
        #expect(result["items"] == .array([]))
        #expect(result["note"] == nil)
    }

    @Test("An item's id is capped at the contract's 200 characters")
    func getPageCapsIDs() {
        let longID = String(repeating: "i", count: 300)
        let item = MCPToolCatalog.pageItem([
            "id": .string(longID), "waiting": .bool(true), "item": Self.item(longID, title: "T"), "decision": .null,
        ])
        #expect(item["id"]?.stringValue?.count == MCPToolCatalog.maxPageIDChars)
        #expect(item["truncated"] == .bool(true))
    }

    /// `page-get`'s answer for a page of `count` items, each about `size`
    /// bytes, all waiting.
    private func bigPage(count: Int, size: Int) -> [String: JSONValue] {
        let summary = String(repeating: "s", count: size)
        return [
            "page": Self.pageRow(itemCount: .int(count), waitingIDs: (0..<count).map { "i\($0)" }),
            "items": .array((0..<count).map { n in
                .object([
                    "id": .string("i\(n)"), "waiting": .bool(true), "decision": .null,
                    "item": Self.item("i\(n)", title: "Item \(n)", extra: ["summary": .string(summary)]),
                ])
            }),
        ]
    }

    @Test("A long page comes back in parts under the size budget, and offset walks it")
    func getPagePagesBySize() throws {
        // 40 items of ~2 KB: past the budget well before the limit.
        let detail = bigPage(count: 40, size: 2_000)
        let first = MCPToolCatalog.pageDetail(detail, waitingOnly: false, limit: 50)
        let firstItems = try #require(first["items"]?.arrayValue)
        #expect(firstItems.count > 1 && firstItems.count < 40)
        let bytes = try JSONEncoder().encode(JSONValue.array(firstItems)).count
        #expect(bytes <= MCPToolCatalog.maxPageItemsBytes + 100)
        #expect(first["total_matching"] == .int(40))
        #expect(first["next_offset"] == .int(firstItems.count))
        #expect(first["note"]?.stringValue?.contains("offset \(firstItems.count)") == true)

        // Walking next_offset returns every item once, in page order.
        var seen: [JSONValue] = firstItems.compactMap { $0.objectValue?["id"] }
        var next = first["next_offset"]?.intValue
        while let offset = next {
            let part = MCPToolCatalog.pageDetail(detail, waitingOnly: false, offset: offset, limit: 50)
            let ids = (part["items"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"] }
            #expect(!ids.isEmpty)
            seen += ids
            next = part["next_offset"]?.intValue
        }
        #expect(seen == (0..<40).map { .string("i\($0)") })
    }

    @Test("limit ends a part too, an oversized item still comes back alone, and a late offset is empty")
    func getPageLimitAndEdges() throws {
        let small = bigPage(count: 5, size: 10)
        let limited = MCPToolCatalog.pageDetail(small, waitingOnly: false, offset: 1, limit: 2)
        #expect((limited["items"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"] } == [.string("i1"), .string("i2")])
        #expect(limited["next_offset"] == .int(3))
        #expect(limited["note"] == nil, "cut by limit, not by size")
        let last = MCPToolCatalog.pageDetail(small, waitingOnly: false, offset: 3, limit: 50)
        #expect(last["returned"] == .int(2))
        #expect(last["next_offset"] == .null)
        let past = MCPToolCatalog.pageDetail(small, waitingOnly: false, offset: 99, limit: 50)
        #expect(past["items"] == .array([]))
        #expect(past["next_offset"] == .null)

        // One item over the budget on its own (capped strings, but many of them).
        let huge = bigPage(count: 2, size: 3_900)
        var states = huge["items"]?.arrayValue ?? []
        if case .object(var first) = states[0], case .object(var item) = first["item"] {
            item["evidence"] = .array((0..<10).map { _ in .string(String(repeating: "e", count: 3_900)) })
            first["item"] = .object(item)
            states[0] = .object(first)
        }
        let alone = MCPToolCatalog.pageDetail(
            ["page": huge["page"] ?? .null, "items": .array(states)], waitingOnly: false, limit: 50)
        #expect(alone["returned"] == .int(1))
        #expect(alone["next_offset"] == .int(1))
    }

    @Test("Long text and long lists are cut, and the item says so")
    func getPageCapsText() {
        let note = String(repeating: "é", count: MCPToolCatalog.maxPageTextChars + 10)
        let evidence = (1...70).map { JSONValue.string("fact \($0)") }
        let item = MCPToolCatalog.pageItem([
            "id": .string("7"), "waiting": .bool(false),
            "item": Self.item("7", title: "T", extra: ["evidence": .array(evidence)]),
            "decision": .object(["status": .string("go"), "note": .string(note)]),
        ])
        #expect(item["evidence"]?.arrayValue?.count == MCPToolCatalog.maxPageListEntries)
        #expect(item["decision"]?.objectValue?["note"]?.stringValue?.count == MCPToolCatalog.maxPageTextChars)
        #expect(item["truncated"] == .bool(true))
    }

    @Test("A Corveil gateway key in a note is redacted")
    func getPageRedactsGatewayKeys() {
        let key = "sk-citadel-TESTTESTTESTTESTTESTTESTTEST"
        let item = MCPToolCatalog.pageItem([
            "id": .string("7"), "waiting": .bool(false), "item": Self.item("7", title: "T"),
            "decision": .object(["status": .string("go"), "note": .string("use \(key)")]),
        ])
        #expect(item["decision"]?.objectValue?["note"]?.stringValue?.contains(key) == false)
    }

    @Test("get_page refuses a missing or malformed url before calling crowd")
    func getPageBadArguments() async {
        for arguments: [String: JSONValue] in [
            [:],
            ["url": .null],
            ["url": .int(3)],
            ["url": .string("Ex4mpleTr1age")],
            ["url": .string(Self.triageURL), "limit": .string("all")],
            ["url": .string(Self.triageURL), "offset": .int(-1)],
        ] {
            let table = PageInvoke([:])
            await #expect(throws: MCPToolInputError.self) {
                _ = try await MCPToolCatalog.getPage.run(arguments, table.invoke)
            }
            #expect(table.calls.isEmpty)
        }
    }

    @Test("A daemon refusal (an unregistered URL) is passed on")
    func getPageUnknownURL() async {
        struct NotRegistered: Error {}
        await #expect(throws: NotRegistered.self) {
            _ = try await MCPToolCatalog.getPage.run(
                ["url": .string(Self.triageURL)], { _, _ in throw NotRegistered() })
        }
    }
}
