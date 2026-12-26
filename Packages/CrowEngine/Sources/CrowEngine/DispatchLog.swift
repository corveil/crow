import CrowCore
import CrowIPC
import Foundation

/// One finished deterministic dispatch, as the primary Manager's locked view
/// lists it (crow#1805).
public struct DispatchLogEntry: Codable, Equatable, Sendable {
    public var id: UUID
    /// When the dispatch finished.
    public var at: Date
    public var url: String
    /// ``DispatchOrigin``'s raw value: `board`, `scratch`, `mcp`,
    /// `crow:auto` or `crow:explore`.
    public var origin: String
    public var explore: Bool
    /// `ok` or `error`, `start-work`'s `status`.
    public var status: String
    /// The created session, when it worked.
    public var sessionID: UUID?
    public var sessionName: String?
    /// The step that failed (`resolve_workspace`, `setup`, …), when it didn't.
    public var step: String?
    /// The failure's message, folded onto one line and capped.
    public var message: String?
    /// The fallback Manager a failed dispatch was handed to (crow#1806).
    public var fallbackSessionID: UUID?
    public var fallbackSessionName: String?
    /// Why a failure was handed to no Manager (crow#1806).
    public var noFallbackReason: String?
    /// The clone the dispatch made first, when the repo had none.
    public var clonedPath: String?

    public init(
        id: UUID = UUID(), at: Date, url: String, origin: String, explore: Bool, status: String,
        sessionID: UUID? = nil, sessionName: String? = nil, step: String? = nil, message: String? = nil,
        fallbackSessionID: UUID? = nil, fallbackSessionName: String? = nil, noFallbackReason: String? = nil,
        clonedPath: String? = nil
    ) {
        self.id = id
        self.at = at
        self.url = url
        self.origin = origin
        self.explore = explore
        self.status = status
        self.sessionID = sessionID
        self.sessionName = sessionName
        self.step = step
        self.message = message
        self.fallbackSessionID = fallbackSessionID
        self.fallbackSessionName = fallbackSessionName
        self.noFallbackReason = noFallbackReason
        self.clonedPath = clonedPath
    }

    /// The longest `message` kept.
    public static let maxMessageLength = 500

    /// The entry for a dispatch that ran to the end.
    public init(outcome: DispatchOutcome, at: Date = Date()) {
        let result = outcome.result
        let message = result["message"]?.stringValue.map {
            String($0.replacingOccurrences(of: "\n", with: " ").prefix(Self.maxMessageLength))
        }
        self.init(
            at: at,
            url: outcome.request.url,
            origin: outcome.request.origin.rawValue,
            explore: outcome.request.explore,
            status: outcome.ok ? "ok" : "error",
            sessionID: outcome.ok ? outcome.sessionID : nil,
            sessionName: outcome.ok ? outcome.sessionName : nil,
            step: outcome.ok ? nil : (result["step"]?.stringValue ?? "?"),
            message: outcome.ok ? nil : message,
            fallbackSessionID: outcome.fallbackManager?.id,
            fallbackSessionName: outcome.fallbackManager?.name,
            noFallbackReason: outcome.ok ? nil : outcome.noFallbackReason,
            clonedPath: result["cloned_path"]?.stringValue)
    }

    /// The wire shape `list-dispatch-log` answers with: snake_case keys, an
    /// ISO 8601 `at`, and null for what an entry doesn't have.
    public var json: JSONValue {
        func uuid(_ id: UUID?) -> JSONValue { id.map { .string($0.uuidString) } ?? .null }
        func text(_ s: String?) -> JSONValue { s.map(JSONValue.string) ?? .null }
        return .object([
            "id": .string(id.uuidString),
            "at": .string(DispatchLog.iso8601(at)),
            "url": .string(url),
            "origin": .string(origin),
            "explore": .bool(explore),
            "status": .string(status),
            "session_id": uuid(sessionID),
            "session_name": text(sessionName),
            "step": text(step),
            "message": text(message),
            "fallback_session_id": uuid(fallbackSessionID),
            "fallback_session_name": text(fallbackSessionName),
            "no_fallback_reason": text(noFallbackReason),
            "cloned_path": text(clonedPath),
        ])
    }
}

/// The deterministic dispatch log (crow#1805): the last ``capacity``
/// dispatches, newest first, in one JSON file beside `crow.sock`
/// (`~/.local/share/crow/dispatch-log.json`), so it survives a `crowd`
/// restart. The primary Manager's locked view reads it through
/// `list-dispatch-log`, and so does `crow dispatch-log`.
///
/// Each record rewrites the file whole (atomically, owner-only). At 200
/// entries that is a few tens of KB, and a dispatch is a `setup.sh` run, so
/// writes are rare.
///
/// One instance per process: records serialize on its lock.
public final class DispatchLog: @unchecked Sendable {
    public static let fileName = "dispatch-log.json"
    /// Entries kept.
    public static let defaultCapacity = 200

    public let directory: URL
    public let capacity: Int
    private let lock = NSLock()

    public init(directory: URL, capacity: Int = DispatchLog.defaultCapacity) {
        self.directory = directory
        self.capacity = max(1, capacity)
    }

    /// `~/.local/share/crow/`, beside `crow.sock` and `web-diag.jsonl`.
    public static var live: DispatchLog {
        DispatchLog(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/crow", isDirectory: true))
    }

    public var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

    /// Add `entry` at the top and drop what falls past ``capacity``.
    public func record(_ entry: DispatchLogEntry) throws {
        lock.lock()
        defer { lock.unlock() }
        var entries = readUnlocked()
        entries.insert(entry, at: 0)
        if entries.count > capacity { entries.removeLast(entries.count - capacity) }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let data = try Self.encoder.encode(entries)
        try data.write(to: fileURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    /// Every stored entry, newest first. A missing or unreadable file is an
    /// empty log.
    public func entries() -> [DispatchLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return readUnlocked()
    }

    private func readUnlocked() -> [DispatchLogEntry] {
        guard let data = try? Data(contentsOf: fileURL),
              let entries = try? Self.decoder.decode([DispatchLogEntry].self, from: data) else { return [] }
        return entries
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

/// `list-dispatch-log` (crow#1805): the dispatch log, newest first, and
/// whether the primary Manager is locked right now.
public enum DispatchLogRPC {
    /// Entries one call answers with, unless `limit` says otherwise.
    public static let defaultLimit = DispatchLog.defaultCapacity

    /// The answer: `entries` (at most `limit`, default all), `locked` (the
    /// flag), `capacity`, and the flag's name and how to turn it off, for the
    /// locked view's note.
    public static func list(
        _ params: [String: JSONValue], log: DispatchLog, locked: Bool
    ) throws -> [String: JSONValue] {
        var limit = defaultLimit
        if let raw = params["limit"], raw != .null {
            guard let value = raw.intValue, value > 0 else {
                throw RPCError.invalidParams("limit must be a positive integer")
            }
            limit = min(value, log.capacity)
        }
        let entries = log.entries().prefix(limit)
        return [
            "entries": .array(entries.map(\.json)),
            "locked": .bool(locked),
            "capacity": .int(log.capacity),
            "flag": .string(PrimaryManagerLock.flag),
            "turn_off": .string(PrimaryManagerLock.howToTurnOff),
        ]
    }
}
