import ArgumentParser
import CrowIPC
import Foundation

/// `crow agent-events` (crow#1620): an SDK session's runtime events by cursor,
/// as the event store keeps them. Prints `get-agent-events` JSON.
public struct AgentEvents: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "agent-events",
        abstract: "Print an SDK session's runtime events after a cursor",
        discussion: """
        Reads the session's events from crowd's event store, oldest first: \
        those whose `session_seq` is above --after (default 0), up to --limit \
        (default 100, at most 1000) and about 1 MiB. `high_water` is the \
        session's newest `session_seq` and `has_more` says more follow; to read \
        on, pass the last event's `session_seq` as --after.

        The store keeps a day of events, and at least the newest 2000 of each \
        session. A cursor older than `pruned_through` gets \
        `snapshot_required: true` and no events: start again from \
        `pruned_through`.

        Only sessions that run, or ran, on the SDK runtime have events. A \
        browser follows the same stream live over its /rpc WebSocket.
        """
    )

    @Option(name: .long, help: "Session UUID")
    var session: String

    @Option(name: .long, help: "Print events after this session_seq (default 0)")
    var after: Int?

    @Option(name: .long, help: "Print at most this many events, 1 to 1000 (default 100)")
    var limit: Int?

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        if let after, after < 0 { throw ValidationError("--after must be 0 or more") }
        if let limit, !(1...1_000).contains(limit) { throw ValidationError("--limit must be from 1 to 1000") }
    }

    public func run() throws {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if let after { params["after_session_seq"] = .int(after) }
        if let limit { params["limit"] = .int(limit) }
        printJSON(try rpc("get-agent-events", params: params))
    }
}
