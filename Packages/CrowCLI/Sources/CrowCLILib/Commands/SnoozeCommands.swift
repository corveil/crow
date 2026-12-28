import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

// MARK: - Session snoozes (crow#1828)

/// `crow snooze-session --session <uuid> (--until <time> | --for <duration> |
/// --indefinitely) [--wake-on review,checks,closed]`.
public struct SnoozeSession: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "snooze-session",
        abstract: "Set a session aside until a time; it wakes early only when it needs you",
        discussion: """
        The session moves to Later in the sidebar, folded by default, and an SDK \
        session's runner parks as soon as nothing holds it. It keeps working: \
        Crow's own prompts (a failing check, a change request) still reach its \
        agent and don't end the snooze.

        crowd checks every 30 s, browsers or not, and ends the snooze at its \
        time, or earlier on the first of these that happens after it was \
        snoozed: an approval, a question, a failed run, a message you send it \
        (not another session's, an MCP client's or Crow's), its agent stopping, \
        anything else that puts a session under Needs you (a merge or rebase \
        Crow gave up on, an approved PR set to Ask me, a second PR, a release \
        that waits on you), or a PR event named in --wake-on (review: a change \
        request or a failing self-review; checks: a check newly failing; \
        closed: merged or closed). A finished run never wakes it. A woken session shows a Woke pill until you open it.

        Give one of --until (ISO 8601; with no zone it is local time), --for \
        (90m, 3h, 1h30m, 2d, 1w) or --indefinitely. It is refused while the \
        agent waits on an approval; with a question open it is allowed, and the \
        question stays open. The primary Manager and a completed or archived \
        session can't be snoozed.

        With --indefinitely Crow also starts no work in the session by itself: \
        it doesn't continue a turn a runner's exit cut short, a job run's \
        remaining prompts wait until the snooze ends, and its PR isn't on the \
        CI queue. A PR set to Ship still merges.

        Crow snoozes a session by itself, with no end time, once it has been \
        idle for 7 days (snoozed_for_idle: true). Such a snooze also ends when \
        the agent works again. Turn it off with crow ui set \
        --move-idle-to-later false.
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Wake at this time: 2026-12-22T09:00 (local), or with a zone (…T15:00:00Z)")
    var until: String?
    @Option(name: .customLong("for"), help: "Wake after this long: 90m, 3h, 1h30m, 2d, 1w")
    var duration: String?
    @Flag(name: .long, help: "Wake only on an event or crow unsnooze-session") var indefinitely = false
    @Option(name: .customLong("wake-on"), help: "Also wake on these PR events: review, checks, closed (comma-separated)")
    var wakeOn: String?

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        let given = [until != nil, duration != nil, indefinitely].filter { $0 }.count
        guard given == 1 else {
            throw ValidationError("Give exactly one of --until, --for or --indefinitely")
        }
        if let until, Self.parseUntil(until) == nil {
            throw ValidationError(
                "--until must be an ISO 8601 time: 2026-12-22T09:00 (local time) or 2026-12-22T15:00:00Z")
        }
        if let duration, SessionSnooze.parseDuration(duration) == nil {
            throw ValidationError("--for must be a duration such as 90m, 3h, 1h30m, 2d or 1w")
        }
        if let wakeOn, SnoozePRWake.parseList(wakeOn) == nil {
            throw ValidationError("--wake-on takes review, checks and/or closed, comma-separated")
        }
    }

    /// An ISO 8601 time with a zone, or a local `yyyy-MM-ddTHH:mm[:ss]` (a
    /// space works for the `T`).
    static func parseUntil(_ raw: String, timeZone: TimeZone = .current) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text) { return date }
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.timeZone = timeZone
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            local.dateFormat = format
            if let date = local.date(from: text) { return date }
        }
        return nil
    }

    /// The `snooze-session` payload: the time as UTC ISO 8601, seconds, or
    /// `indefinitely`; the PR events when given.
    func sentParams() -> [String: JSONValue] {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if indefinitely {
            params["indefinitely"] = .bool(true)
        } else if let duration, let seconds = SessionSnooze.parseDuration(duration) {
            params["for_seconds"] = .double(seconds)
        } else if let until, let date = Self.parseUntil(until) {
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime]
            params["until"] = .string(fmt.string(from: date))
        }
        if let wakeOn, let events = SnoozePRWake.parseList(wakeOn), !events.isEmpty {
            params["wake_on"] = .array(events.map { .string($0.rawValue) })
        }
        return params
    }

    public func run() throws {
        printJSON(try rpc("snooze-session", params: sentParams()))
    }
}

/// `crow unsnooze-session --session <uuid>`.
public struct UnsnoozeSession: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "unsnooze-session",
        abstract: "End a session's snooze now",
        discussion: """
        The session goes back to Needs you or Working in the sidebar. This is your choice, \
        not a wake, so it shows no Woke pill and last_snooze_wake_at stays as \
        it was. A session that isn't snoozed is left as it is (was_snoozed: \
        false).
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws { try validateUUID(session, label: "session UUID") }

    public func run() throws {
        printJSON(try rpc("unsnooze-session", params: ["session_id": .string(session)]))
    }
}
