import Foundation

/// A registered page as it stands now: what its local `items.json` and last
/// decisions read say (CROW-1712).
public struct DecisionPageSummary: Equatable, Sendable {
    /// The page's title: `items.json`'s, else the registered one.
    public var title: String?
    /// `run_id` and `run_at` from `items.json`: which run built the items, and when.
    public var runID: String?
    public var runAt: String?
    /// How many items the page asks about. Nil when it has no readable `items.json`.
    public var itemCount: Int?
    /// How many of them wait on a person: no decision doc, or one with no
    /// `status` and no note (docs/decision-pages.md, "What is waiting").
    /// Nil when it has no readable `items.json`.
    public var waiting: Int?
    /// Their ids, in page order.
    public var waitingIDs: [String]
    /// When the decisions were last read (the read's newest file), or nil when
    /// none was read. Every item counts as waiting until one is.
    public var decisionsAt: Date?
    /// Why the counts are missing, when a registered `items.json` can't be read.
    public var problem: String?

    public init(
        title: String? = nil, runID: String? = nil, runAt: String? = nil,
        itemCount: Int? = nil, waiting: Int? = nil, waitingIDs: [String] = [],
        decisionsAt: Date? = nil, problem: String? = nil
    ) {
        self.title = title
        self.runID = runID
        self.runAt = runAt
        self.itemCount = itemCount
        self.waiting = waiting
        self.waitingIDs = waitingIDs
        self.decisionsAt = decisionsAt
        self.problem = problem
    }
}

/// A page's `items.json`, as far as the registry needs it. Readers ignore
/// fields they don't know (docs/decision-pages.md).
public struct DecisionPageItems: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public var id: String
        public var title: String?
        /// The `value` of each of the item's choices.
        public var choices: [String]
    }

    public var contract: String
    public var surface: String?
    public var title: String?
    public var runID: String?
    public var runAt: String?
    public var pageURL: String?
    public var items: [Item]
}

/// One item of a page with its decision, as `crow page get` and MCP's
/// `get_page` show it (CROW-1716).
///
/// The item and its decision doc are kept as JSON object bytes, every field
/// included, so a reader gets them as the page and the viewer wrote them,
/// fields this Crow doesn't know included.
public struct DecisionPageItemState: Equatable, Sendable {
    public var id: String
    /// The item as `items.json` holds it: a JSON object.
    public var item: Data
    /// Its decision doc from the last read-back, a JSON object, or nil when it
    /// has none.
    public var decision: Data?
    /// Waiting on a person, as `waiting` counts it.
    public var waiting: Bool

    public init(id: String, item: Data, decision: Data?, waiting: Bool) {
        self.id = id
        self.item = item
        self.decision = decision
        self.waiting = waiting
    }
}

/// A registered page with each of its items (CROW-1716).
public struct DecisionPageDetail: Equatable, Sendable {
    /// The same summary `crow page list` shows, from the same read.
    public var summary: DecisionPageSummary
    /// Every item, in page order. Nil when the page has no readable
    /// `items.json`: none registered, or one with a `problem`.
    public var items: [DecisionPageItemState]?

    public init(summary: DecisionPageSummary, items: [DecisionPageItemState]?) {
        self.summary = summary
        self.items = items
    }
}

/// Reads a page's items and decisions and says what waits on a person
/// (CROW-1712). Pure file reads, no network: the decisions are whatever the
/// page's skill last read back with `ArtifactData list`.
public enum DecisionPageStatus {
    /// The only contract this Crow reads.
    public static let contract = "decision-page/1"
    /// Caps on what one read may load. An `items.json` is a few hundred KB at
    /// most; a decision doc is a status and a note of up to 4,000 characters.
    public static let maxItemsBytes = 8 << 20
    public static let maxDecisionBytes = 1 << 20
    public static let maxDecisionDocs = 5000

    // MARK: - Summary

    /// The page's title, run and waiting count. Never throws: a page whose
    /// `items.json` can't be read is listed with a `problem` instead.
    public static func summarize(_ page: RegisteredPage) -> DecisionPageSummary {
        guard let itemsPath = page.items else {
            return DecisionPageSummary(title: page.title)
        }
        let items: DecisionPageItems
        do {
            items = try loadItems(path: itemsPath)
        } catch {
            return unreadable(page, error)
        }
        let read = page.decisions.flatMap(loadDecisions(path:))
        return summary(page, items: items, read: read)
    }

    /// The page's summary and every item with its decision, from one read of
    /// its `items.json` and decisions, so the items agree with the counts
    /// (CROW-1716). Never throws: a page whose `items.json` can't be read has
    /// nil items and a `problem`.
    public static func detail(_ page: RegisteredPage) -> DecisionPageDetail {
        guard let itemsPath = page.items else {
            return DecisionPageDetail(summary: DecisionPageSummary(title: page.title), items: nil)
        }
        let document: (items: DecisionPageItems, bodies: [[String: Any]])
        do {
            document = try loadItemsDocument(path: itemsPath)
        } catch {
            return DecisionPageDetail(summary: unreadable(page, error), items: nil)
        }
        let read = page.decisions.flatMap(loadDecisions(path:))
        var states: [DecisionPageItemState] = []
        for (item, body) in zip(document.items.items, document.bodies) {
            let doc = read?.docs[item.id]
            states.append(DecisionPageItemState(
                id: item.id,
                item: objectData(body) ?? Data("{}".utf8),
                decision: doc.flatMap(objectData),
                waiting: isWaiting(item, doc: doc)))
        }
        return DecisionPageDetail(summary: summary(page, items: document.items, read: read), items: states)
    }

    private static func summary(
        _ page: RegisteredPage, items: DecisionPageItems,
        read: (docs: [String: [String: Any]], at: Date?)?
    ) -> DecisionPageSummary {
        let waitingIDs = items.items
            .filter { isWaiting($0, doc: read?.docs[$0.id]) }
            .map(\.id)
        return DecisionPageSummary(
            title: items.title ?? page.title,
            runID: items.runID,
            runAt: items.runAt,
            itemCount: items.items.count,
            waiting: waitingIDs.count,
            waitingIDs: waitingIDs,
            decisionsAt: read?.at)
    }

    private static func unreadable(_ page: RegisteredPage, _ error: Error) -> DecisionPageSummary {
        DecisionPageSummary(
            title: page.title,
            problem: (error as? PageRegistryError)?.errorDescription ?? error.localizedDescription)
    }

    /// A JSON object as bytes, keys sorted so the same object always encodes
    /// the same way. Nil for a value `JSONSerialization` can't write.
    private static func objectData(_ object: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(object) else { return nil }
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// Whether `item` waits on a person, given its decision doc (nil: none).
    ///
    /// A doc decides its item with a `status` that is one of the item's choice
    /// values (any non-empty string when the item lists none), or with a
    /// non-blank `note`. A status the item doesn't offer is read as undecided,
    /// as `/crow-triage`'s readback reads it.
    public static func isWaiting(_ item: DecisionPageItems.Item, doc: [String: Any]?) -> Bool {
        guard let doc else { return true }
        if let status = doc["status"] as? String, !status.isEmpty,
           item.choices.isEmpty || item.choices.contains(status) {
            return false
        }
        if let note = doc["note"] as? String,
           !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        return true
    }

    // MARK: - items.json

    /// Loads and checks a page's `items.json`. Throws ``PageRegistryError``
    /// with a reason a person can act on.
    public static func loadItems(path: String) throws -> DecisionPageItems {
        try loadItemsDocument(path: path).items
    }

    /// ``loadItems(path:)``, with each item's whole object beside it, in the
    /// same order.
    private static func loadItemsDocument(path: String) throws -> (items: DecisionPageItems, bodies: [[String: Any]]) {
        let object = try readJSONObject(path: path, cap: maxItemsBytes, what: "items file")
        guard let contract = object["contract"] as? String else {
            throw PageRegistryError.invalid(
                "\(path) has no `contract`; it isn't a decision page's items.json (docs/decision-pages.md)")
        }
        guard contract == Self.contract else {
            throw PageRegistryError.invalid(
                "\(path) is contract \(contract); this Crow reads \(Self.contract)")
        }
        guard let rawItems = object["items"] as? [Any] else {
            throw PageRegistryError.invalid("\(path) has no `items` array")
        }
        var items: [DecisionPageItems.Item] = []
        var bodies: [[String: Any]] = []
        for (index, raw) in rawItems.enumerated() {
            guard let entry = raw as? [String: Any], let id = entry["id"] as? String, !id.isEmpty else {
                throw PageRegistryError.invalid("\(path): item \(index) has no string `id`")
            }
            let choices = (entry["choices"] as? [Any] ?? []).compactMap {
                ($0 as? [String: Any])?["value"] as? String
            }
            items.append(.init(id: id, title: entry["title"] as? String, choices: choices))
            bodies.append(entry)
        }
        let parsed = DecisionPageItems(
            contract: contract,
            surface: object["surface"] as? String,
            title: object["title"] as? String,
            runID: object["run_id"] as? String,
            runAt: object["run_at"] as? String,
            pageURL: object["page_url"] as? String,
            items: items)
        return (parsed, bodies)
    }

    // MARK: - Decisions

    /// The decision docs at `path`, keyed by doc id, with the time of the read.
    /// Nil when nothing is there (no read yet).
    ///
    /// `path` is the directory `ArtifactData list` wrote with `out_dir`
    /// (`<id>.json`, one doc each), or one JSON file: an array of docs, an
    /// `{id: doc}` map, or the inline `list` output (one `{id, data, version}`
    /// per line), the forms `/crow-triage`'s readback takes. A doc wrapped as
    /// `{data: {...}}` is unwrapped. Unreadable docs are skipped: viewers wrote
    /// them, so they never decide an item.
    public static func loadDecisions(path: String) -> (docs: [String: [String: Any]], at: Date?)? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return nil }
        if isDir.boolValue {
            return loadDecisionDirectory(path)
        }
        guard let data = readCapped(path: path, cap: maxItemsBytes) else { return nil }
        return (docsFromFile(data), modificationDate(path))
    }

    private static func loadDecisionDirectory(_ path: String) -> (docs: [String: [String: Any]], at: Date?) {
        let fm = FileManager.default
        var newest = modificationDate(path)
        var docs: [String: [String: Any]] = [:]
        let names = ((try? fm.contentsOfDirectory(atPath: path)) ?? [])
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
            .sorted()
            .prefix(maxDecisionDocs)
        for name in names {
            let file = (path as NSString).appendingPathComponent(name)
            if let at = modificationDate(file), newest.map({ at > $0 }) ?? true { newest = at }
            guard let data = readCapped(path: file, cap: maxDecisionBytes),
                  let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            docs[String(name.dropLast(".json".count))] = body(doc)
        }
        return (docs, newest)
    }

    private static func docsFromFile(_ data: Data) -> [String: [String: Any]] {
        var docs: [String: [String: Any]] = [:]
        func add(_ value: Any) {
            guard let doc = value as? [String: Any],
                  let id = (doc["id"] ?? doc["doc_id"] ?? doc["docId"]) as? String else { return }
            docs[id] = body(doc)
        }
        if let whole = try? JSONSerialization.jsonObject(with: data) {
            if let array = whole as? [Any] {
                array.forEach(add)
            } else if let object = whole as? [String: Any] {
                if object["id"] is String, object["data"] is [String: Any] {
                    add(object)
                } else {
                    for (id, value) in object {
                        if let doc = value as? [String: Any] { docs[id] = body(doc) }
                    }
                }
            }
            return docs
        }
        // JSON Lines: the inline `ArtifactData list` output.
        for line in data.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
            if let value = try? JSONSerialization.jsonObject(with: Data(line)) { add(value) }
        }
        return docs
    }

    /// A doc arrives as its bare body or wrapped with metadata (`{data, version}`).
    private static func body(_ doc: [String: Any]) -> [String: Any] {
        (doc["data"] as? [String: Any]) ?? doc
    }

    // MARK: - Files

    private static func readJSONObject(path: String, cap: Int, what: String) throws -> [String: Any] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            throw PageRegistryError.invalid("\(what) not found: \(path)")
        }
        guard let data = readCapped(path: path, cap: cap) else {
            throw PageRegistryError.invalid("\(what) is unreadable or larger than \(cap >> 20) MiB: \(path)")
        }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw PageRegistryError.invalid("\(what) is not a JSON object: \(path)")
        }
        return object
    }

    /// The file's bytes, or nil when it isn't a regular file, can't be read, or
    /// is over `cap`. A symlink is followed to what it names.
    private static func readCapped(path: String, cap: Int) -> Data? {
        let target = (path as NSString).resolvingSymlinksInPath
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: target),
              (attributes[.type] as? FileAttributeType) == .typeRegular else { return nil }
        let raw = attributes[.size]
        guard let size = (raw as? Int) ?? (raw as? UInt64).map(Int.init) ?? (raw as? NSNumber)?.intValue,
              size <= cap else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: target))
    }

    private static func modificationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }
}
