import ArgumentParser
import CrowIPC
import Foundation

// The web client's diagnostic log (crow#1801). The web UI batches counts, ids
// and timings to crowd (`web-diag`), which appends them to
// ~/.local/share/crow/web-diag.jsonl; `tail` reads them back through
// `list-web-diag`, so an agent can look at what a browser with no inspector
// attached (an iPad) saw around a moment the operator names.

// MARK: - crow web-diag

public struct WebDiag: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "web-diag",
        abstract: "Read the web UI's diagnostic log",
        discussion: """
        Each open web UI page sends crowd a snapshot about every 60 s (DOM, chat \
        and sidebar counts, running animations, canvases, main-thread stalls, the \
        current view) and an event for each WebGL context loss, visibility change, \
        pagehide/pageshow, online/offline and /rpc reconnect. Every event carries \
        the page load's client_id, the browser's user agent (ua), ts (the \
        browser's clock), t (ms since that page loaded) and received_at (crowd's \
        clock). No prompts, transcript text or keys are logged.

        The log is ~/.local/share/crow/web-diag.jsonl, capped at 2 MiB with one \
        rotated generation (web-diag.jsonl.1).
        """,
        subcommands: [WebDiagTail.self]
    )

    public init() {}
}

/// `30s`, `10m`, `2h`, `1d`, or an ISO 8601 time. crowd parses it again; this
/// only rejects a typo before the round trip.
func validateWebDiagSince(_ raw: String) throws {
    let text = raw.trimmingCharacters(in: .whitespaces)
    if let unit = text.last, "smhd".contains(unit), Double(text.dropLast()).map({ $0 >= 0 }) == true { return }
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if fractional.date(from: text) != nil || ISO8601DateFormatter().date(from: text) != nil { return }
    throw ValidationError("--since must be a duration (30s, 10m, 2h, 1d) or an ISO 8601 time (got \(raw))")
}

public struct WebDiagTail: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "tail",
        abstract: "Print the newest web UI diagnostic events, oldest first",
        discussion: """
        clients lists one row per page load that matched (client_id, ua, events, \
        first_received_at, last_received_at); events are the newest --limit of \
        them. --since filters on received_at. Look for webgl_context_lost and \
        compare the snapshots before it.
        """
    )

    @Option(name: .customLong("client"), help: "One page load's client_id (or a prefix of it)")
    var client: String?

    @Option(name: .customLong("since"), help: "Only events crowd received since then: 30s, 10m, 2h, 1d, or an ISO 8601 time")
    var since: String?

    @Option(name: .customLong("type"), help: "Only this event type (snapshot, webgl_context_lost, visibility, ...)")
    var type: String?

    @Option(name: .customLong("limit"), help: "At most this many events (default 200, max 5000)")
    var limit: Int?

    public init() {}

    public func validate() throws {
        if let since { try validateWebDiagSince(since) }
        if let limit, limit <= 0 { throw ValidationError("--limit must be a positive number") }
    }

    public func run() throws {
        var params: [String: JSONValue] = [:]
        if let client { params["client_id"] = .string(client) }
        if let since { params["since"] = .string(since) }
        if let type { params["type"] = .string(type) }
        if let limit { params["limit"] = .int(limit) }
        printJSON(try rpc("list-web-diag", params: params))
    }
}
