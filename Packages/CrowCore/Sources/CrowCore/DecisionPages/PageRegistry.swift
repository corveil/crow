import Foundation

/// One decision page this machine published (CROW-1712, epic #1707 T6).
///
/// A decision page is a claude.ai Artifact a skill publishes (`/crow-triage`,
/// `/crow-backlog-brief`, `/crow-release-review`, …). Each skill keeps the
/// page's URL in its own folder, so before the registry nothing could say which
/// pages exist. The registry is that list: the skills record their page on
/// every publish with `crow page register`, and `crow page list`, the control
/// room page, the session's Artifacts strip (T9) and MCP (T10) read it.
///
/// The record holds **where** the page's data is, not the data itself. Its
/// title, run and waiting count are read from the page's local `items.json`
/// and last decisions read each time it is listed (``DecisionPageStatus``), so
/// a read-back that refreshes the decisions moves the count without another
/// register.
public struct RegisteredPage: Codable, Equatable, Sendable {
    /// The page's claude.ai URL. The registry's key: registering the same URL
    /// again updates the page in place.
    public var url: String
    /// The skill that publishes the page: `crow-triage`, `crow-backlog-brief`.
    public var surface: String
    /// Absolute path of the page's local `published/items.json`
    /// (docs/decision-pages.md), or nil for a page that doesn't publish its
    /// items as data yet.
    public var items: String?
    /// Absolute path of the page's last decisions read: the directory
    /// `ArtifactData list` wrote (`raw/decisions/<id>.json`) or one JSON file.
    /// Nil when the skill names none; every item then counts as waiting.
    public var decisions: String?
    /// The Crow session that published it (usually its Manager), uppercase UUID.
    public var session: String?
    /// A title for a page with no `items.json`. A page that has one is listed
    /// under the title in it.
    public var title: String?
    /// When the URL was first registered.
    public var registeredAt: Date
    /// When the page was last registered: the skills register on every
    /// publish, so this is the loop's last run that published.
    public var lastRun: Date

    public init(
        url: String, surface: String, items: String? = nil, decisions: String? = nil,
        session: String? = nil, title: String? = nil, registeredAt: Date, lastRun: Date
    ) {
        self.url = url
        self.surface = surface
        self.items = items
        self.decisions = decisions
        self.session = session
        self.title = title
        self.registeredAt = registeredAt
        self.lastRun = lastRun
    }

    enum CodingKeys: String, CodingKey {
        case url, surface, items, decisions, session, title
        case registeredAt = "registered_at"
        case lastRun = "last_run"
    }
}

/// What `crow page register` asks for. A nil optional keeps what the page
/// already has, so a later register that names fewer flags never erases one.
public struct PageRegistration: Equatable, Sendable {
    public var url: String
    public var surface: String
    public var items: String?
    public var decisions: String?
    public var session: String?
    public var title: String?

    public init(
        url: String, surface: String, items: String? = nil, decisions: String? = nil,
        session: String? = nil, title: String? = nil
    ) {
        self.url = url
        self.surface = surface
        self.items = items
        self.decisions = decisions
        self.session = session
        self.title = title
    }
}

public enum PageRegistryError: Error, Equatable, LocalizedError {
    /// A field fails validation; the message names it.
    case invalid(String)
    /// `pages.json` exists but isn't a registry. Nothing is written over it.
    case unreadable(String)

    public var errorDescription: String? {
        switch self {
        case .invalid(let message), .unreadable(let message): message
        }
    }
}

/// The page registry at `{devRoot}/.claude/pages.json` (CROW-1712).
///
/// `crowd` is its only writer (`page-register`, `page-remove`); every read and
/// write of the file goes through one process-wide lock, so two registers at
/// once can't lose each other's page. The file is a few KB, rewritten whole
/// and atomically on each change.
public final class PageRegistry: @unchecked Sendable {
    public static let fileName = "pages.json"
    public static let formatVersion = 1
    /// Upper bounds on what one record may hold. A registry is a handful of
    /// pages, so these only stop a runaway caller.
    public static let maxURLLength = 2048
    public static let maxTitleLength = 300
    public static let maxPathLength = 4096
    public static let maxPages = 500

    /// The registry's path under a dev root.
    public static func path(devRoot: String) -> String {
        ((devRoot as NSString).appendingPathComponent(".claude") as NSString)
            .appendingPathComponent(fileName)
    }

    /// Process-wide, not per instance: `crowd` builds a registry per request,
    /// and two instances on one file must still serialize.
    private static let lock = NSLock()

    public let path: String

    public convenience init(devRoot: String) {
        self.init(path: Self.path(devRoot: devRoot))
    }

    public init(path: String) {
        self.path = path
    }

    private struct File: Codable {
        var version: Int
        var pages: [RegisteredPage]
    }

    // MARK: - Reads and writes

    /// Every registered page, in the order they were first registered.
    /// A missing file is an empty registry.
    public func pages() throws -> [RegisteredPage] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return try load()
    }

    /// Records a page, or updates the one already at `registration.url`:
    /// `surface` is replaced, each optional field that is set replaces the
    /// stored one, `last_run` becomes `now`, and `registered_at` stays.
    @discardableResult
    public func register(
        _ registration: PageRegistration, now: Date = Date()
    ) throws -> (page: RegisteredPage, created: Bool) {
        let clean = try Self.validated(registration)
        // Whole seconds: the file stores ISO 8601 without fractions, so the
        // page returned here matches the one a later list reads back.
        let now = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var pages = try load()
        if let index = pages.firstIndex(where: { $0.url == clean.url }) {
            var page = pages[index]
            page.surface = clean.surface
            if let items = clean.items { page.items = items }
            if let decisions = clean.decisions { page.decisions = decisions }
            if let session = clean.session { page.session = session }
            if let title = clean.title { page.title = title }
            page.lastRun = now
            pages[index] = page
            try save(pages)
            return (page, false)
        }
        guard pages.count < Self.maxPages else {
            throw PageRegistryError.invalid(
                "the registry already holds \(Self.maxPages) pages; remove some with `crow page remove`")
        }
        let page = RegisteredPage(
            url: clean.url, surface: clean.surface, items: clean.items,
            decisions: clean.decisions, session: clean.session, title: clean.title,
            registeredAt: now, lastRun: now)
        pages.append(page)
        try save(pages)
        return (page, true)
    }

    /// Removes the page at `url`. Returns it, or nil when none is registered there.
    @discardableResult
    public func remove(url: String) throws -> RegisteredPage? {
        let url = try Self.validatedURL(url)
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var pages = try load()
        guard let index = pages.firstIndex(where: { $0.url == url }) else { return nil }
        let removed = pages.remove(at: index)
        try save(pages)
        return removed
    }

    private func load() throws -> [RegisteredPage] {
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw PageRegistryError.unreadable("cannot read \(path): \(error.localizedDescription)")
        }
        do {
            let file = try Self.decoder.decode(File.self, from: data)
            guard file.version == Self.formatVersion else {
                throw PageRegistryError.unreadable(
                    "\(path) is registry version \(file.version); this Crow reads version \(Self.formatVersion)")
            }
            return file.pages
        } catch let error as PageRegistryError {
            throw error
        } catch {
            throw PageRegistryError.unreadable(
                "\(path) is not a page registry; fix or remove it (\(error.localizedDescription))")
        }
    }

    private func save(_ pages: [RegisteredPage]) throws {
        let dir = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let data = try Self.encoder.encode(File(version: Self.formatVersion, pages: pages))
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            throw PageRegistryError.unreadable("cannot write \(path): \(error.localizedDescription)")
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    // MARK: - Validation

    /// The registration with every field checked and trimmed. Shared by the CLI
    /// (to fail before the round trip) and `crowd` (the authority).
    public static func validated(_ registration: PageRegistration) throws -> PageRegistration {
        PageRegistration(
            url: try validatedURL(registration.url),
            surface: try validatedSurface(registration.surface),
            items: try registration.items.map { try validatedPath($0, flag: "--items") },
            decisions: try registration.decisions.map { try validatedPath($0, flag: "--decisions") },
            session: try registration.session.map(validatedSession),
            title: try registration.title.map(validatedTitle))
    }

    /// An `http(s)` URL with a host and no whitespace, trimmed.
    public static func validatedURL(_ value: String) throws -> String {
        let url = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { throw PageRegistryError.invalid("--url is empty") }
        guard url.count <= maxURLLength else {
            throw PageRegistryError.invalid("--url is longer than \(maxURLLength) characters")
        }
        let lower = url.lowercased()
        guard lower.hasPrefix("https://") || lower.hasPrefix("http://"),
              url.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let parsed = URL(string: url), let host = parsed.host, !host.isEmpty else {
            throw PageRegistryError.invalid("--url must be an http(s) URL: \(url)")
        }
        return url
    }

    /// A skill name: lowercase letters, digits, `.`, `_` and `-`, starting with
    /// a letter or digit, up to 64 characters.
    public static func validatedSurface(_ value: String) throws -> String {
        let surface = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789._-")
        guard let first = surface.first, first.isLetter || first.isNumber,
              surface.count <= 64, surface.allSatisfy({ allowed.contains($0) }) else {
            throw PageRegistryError.invalid(
                "--surface must be a skill name such as crow-triage (lowercase letters, digits, . _ -): \(value)")
        }
        return surface
    }

    /// An absolute path, standardized. `crowd` reads it, so a relative path
    /// would resolve against the daemon's directory, not the caller's.
    public static func validatedPath(_ value: String, flag: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else {
            throw PageRegistryError.invalid("\(flag) must be an absolute path: \(value)")
        }
        guard trimmed.count <= maxPathLength, !trimmed.contains("\0") else {
            throw PageRegistryError.invalid("\(flag) is not a usable path")
        }
        return (trimmed as NSString).standardizingPath
    }

    /// A session UUID, uppercased as Crow stores them.
    public static func validatedSession(_ value: String) throws -> String {
        guard let id = UUID(uuidString: value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw PageRegistryError.invalid("--session must be a session UUID: \(value)")
        }
        return id.uuidString
    }

    /// A one-line title, trimmed, with control characters turned into spaces.
    public static func validatedTitle(_ value: String) throws -> String {
        let oneLine = String(value.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : Character($0)
        }).trimmingCharacters(in: .whitespaces)
        guard !oneLine.isEmpty else { throw PageRegistryError.invalid("--title is empty") }
        guard oneLine.count <= maxTitleLength else {
            throw PageRegistryError.invalid("--title is longer than \(maxTitleLength) characters")
        }
        return oneLine
    }
}
