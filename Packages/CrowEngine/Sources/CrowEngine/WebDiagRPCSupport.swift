import CrowIPC
import Foundation

/// The web client's diagnostic log (crow#1801).
///
/// The web UI on an iPad has no attached inspector, so when its particle crow
/// freezes (a WebGL context loss) and the page starts to flicker, nothing on the
/// device records what led up to it. The client batches small diagnostic events
/// (counts, ids and timings, never prompts or transcript text) to `crowd` over
/// `web-diag`, and this type appends them, one JSON object per line, to
/// `~/.local/share/crow/web-diag.jsonl`. `crow web-diag tail` reads them back.
///
/// The file is capped: once an append would push it past ``maxBytes`` it moves
/// to `web-diag.jsonl.1` (replacing the previous generation) and a fresh file
/// starts, so the log never holds more than about twice ``maxBytes`` on disk.
/// Both files are owner-only.
///
/// One instance per process: appends serialize on its lock, and two instances
/// on the same directory could each rotate under the other.
public final class WebDiagLog: @unchecked Sendable {
    public static let fileName = "web-diag.jsonl"
    /// 2 MiB per generation: days of 60 s snapshots from a few clients.
    public static let defaultMaxBytes = 2 * 1024 * 1024

    public let directory: URL
    public let maxBytes: Int
    private let lock = NSLock()

    public init(directory: URL, maxBytes: Int = WebDiagLog.defaultMaxBytes) {
        self.directory = directory
        self.maxBytes = max(1024, maxBytes)
    }

    /// `~/.local/share/crow/`, beside `crow.sock`.
    public static var live: WebDiagLog {
        WebDiagLog(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/crow", isDirectory: true))
    }

    public var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    public var rotatedURL: URL { directory.appendingPathComponent(Self.fileName + ".1") }

    /// Append encoded lines (each one JSON object, no newline). Rotates first
    /// when the batch would push the current file past ``maxBytes``.
    public func append(lines: [Data]) throws {
        guard !lines.isEmpty else { return }
        var blob = Data()
        for line in lines {
            blob.append(line)
            blob.append(0x0A)
        }
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        // attributesOfItem, not URL.resourceValues: those are cached per URL
        // instance and report a stale size on a re-stat.
        let current = ((try? fm.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber)?.intValue ?? 0
        if current > 0, current + blob.count > maxBytes {
            try? fm.removeItem(at: rotatedURL)
            try fm.moveItem(at: fileURL, to: rotatedURL)
        }
        if !fm.fileExists(atPath: fileURL.path) {
            guard fm.createFile(atPath: fileURL.path, contents: nil,
                                attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: blob)
    }

    /// Every stored event, oldest first: the rotated generation, then the
    /// current file. A line that doesn't parse as a JSON object is skipped.
    public func readEvents() -> [[String: JSONValue]] {
        lock.lock()
        let datas = [rotatedURL, fileURL].compactMap { try? Data(contentsOf: $0) }
        lock.unlock()
        let decoder = JSONDecoder()
        var events: [[String: JSONValue]] = []
        for data in datas {
            for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
                if case .object(let object)? = try? decoder.decode(JSONValue.self, from: Data(line)) {
                    events.append(object)
                }
            }
        }
        return events
    }
}

/// Bodies of `web-diag` (the web client's batch append) and `list-web-diag`
/// (`crow web-diag tail`), crow#1801.
public enum WebDiagRPC {
    /// Events one `web-diag` call may carry. The client sends at most 50.
    public static let maxEventsPerBatch = 100
    /// One stored line, after `client_id`, `ua` and `received_at` are added.
    public static let maxEventBytes = 8 * 1024
    public static let maxClientIDLength = 64
    public static let maxUserAgentLength = 512
    public static let maxTypeLength = 64
    public static let defaultLimit = 200
    public static let maxLimit = 5000

    /// `web-diag`: validate a batch, stamp each event with the batch's
    /// `client_id` and `ua` and the daemon's `received_at`, and append it.
    /// An event that is not an object, has no `type`, or encodes past
    /// ``maxEventBytes`` is dropped and counted, not stored.
    public static func ingest(
        _ params: [String: JSONValue], log: WebDiagLog, now: Date = Date()
    ) throws -> [String: JSONValue] {
        guard let clientID = params["client_id"]?.stringValue, isValidClientID(clientID) else {
            throw RPCError.invalidParams(
                "client_id required: 1–\(maxClientIDLength) letters, digits, '-' or '_'")
        }
        guard let events = params["events"]?.arrayValue else {
            throw RPCError.invalidParams("events required (an array of event objects)")
        }
        guard events.count <= maxEventsPerBatch else {
            throw RPCError.invalidParams("at most \(maxEventsPerBatch) events per call (got \(events.count))")
        }
        let ua = params["ua"]?.stringValue.map { String($0.prefix(maxUserAgentLength)) }
        let receivedAt = iso8601String(now)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var lines: [Data] = []
        var dropped = 0
        for event in events {
            guard var object = event.objectValue,
                  let type = object["type"]?.stringValue, !type.isEmpty, type.count <= maxTypeLength
            else { dropped += 1; continue }
            object["client_id"] = .string(clientID)
            if let ua { object["ua"] = .string(ua) }
            object["received_at"] = .string(receivedAt)
            guard let line = try? encoder.encode(JSONValue.object(object)), line.count <= maxEventBytes else {
                dropped += 1
                continue
            }
            lines.append(line)
        }
        do {
            try log.append(lines: lines)
        } catch {
            throw RPCError.applicationError("Couldn't write \(log.fileURL.path): \(error.localizedDescription)")
        }
        return ["accepted": .int(lines.count), "dropped": .int(dropped)]
    }

    /// `list-web-diag`: the newest `limit` stored events (oldest first) that
    /// match `client_id` (exact, or a prefix of the id), `type` and `since`
    /// (by the daemon's `received_at`), plus one summary row per client.
    public static func list(
        _ params: [String: JSONValue], log: WebDiagLog, now: Date = Date()
    ) throws -> [String: JSONValue] {
        let client = params["client_id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let type = params["type"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        var since: Date?
        if let raw = params["since"]?.stringValue, !raw.isEmpty {
            guard let parsed = parseSince(raw, now: now) else {
                throw RPCError.invalidParams(
                    "since must be a duration (30s, 10m, 2h, 1d) or an ISO 8601 time (got \(raw))")
            }
            since = parsed
        }
        var limit = defaultLimit
        if let value = params["limit"] {
            guard let n = value.intValue ?? value.stringValue.flatMap({ Int($0) }), n > 0 else {
                throw RPCError.invalidParams("limit must be a positive number")
            }
            limit = min(n, maxLimit)
        }

        let matching = log.readEvents().filter { event in
            if let client {
                guard let id = event["client_id"]?.stringValue, id.hasPrefix(client) else { return false }
            }
            if let type, event["type"]?.stringValue != type { return false }
            if let since {
                guard let stamp = event["received_at"]?.stringValue.flatMap(parseISO8601),
                      stamp >= since else { return false }
            }
            return true
        }

        // One row per client, in order of first appearance.
        var order: [String] = []
        var summary: [String: [String: JSONValue]] = [:]
        for event in matching {
            let id = event["client_id"]?.stringValue ?? ""
            if var row = summary[id] {
                row["events"] = .int((row["events"]?.intValue ?? 0) + 1)
                row["last_received_at"] = event["received_at"] ?? .null
                if let ua = event["ua"] { row["ua"] = ua }
                summary[id] = row
            } else {
                order.append(id)
                summary[id] = [
                    "client_id": .string(id),
                    "ua": event["ua"] ?? .null,
                    "events": .int(1),
                    "first_received_at": event["received_at"] ?? .null,
                    "last_received_at": event["received_at"] ?? .null,
                ]
            }
        }

        let tail = matching.suffix(limit)
        return [
            "file": .string(log.fileURL.path),
            "count": .int(tail.count),
            "matched": .int(matching.count),
            "truncated": .bool(matching.count > tail.count),
            "clients": .array(order.compactMap { summary[$0].map { JSONValue.object($0) } }),
            "events": .array(tail.map { JSONValue.object($0) }),
        ]
    }

    // MARK: - Helpers

    static func isValidClientID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= maxClientIDLength
            && id.unicodeScalars.allSatisfy { scalar in
                scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_")
            }
    }

    /// `30s`, `10m`, `2h`, `1d` back from `now`, or an ISO 8601 time.
    public static func parseSince(_ raw: String, now: Date) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        if let unit = text.last, let n = Double(text.dropLast()), n >= 0 {
            let seconds: Double? = switch unit {
            case "s": 1
            case "m": 60
            case "h": 3600
            case "d": 86400
            default: nil
            }
            if let seconds { return now.addingTimeInterval(-n * seconds) }
        }
        return parseISO8601(text)
    }

    static func parseISO8601(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }

    static func iso8601String(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
