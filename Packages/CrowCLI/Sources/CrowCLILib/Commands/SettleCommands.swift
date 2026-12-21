import ArgumentParser
import CrowIPC
import Foundation

// MARK: - Settled sessions (crow#1827)

/// `crow settle-session --session <uuid>`: set a session aside as done for now.
public struct SettleSession: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "settle-session",
        abstract: "Settle a session as done for now: it leaves Active for Settled, and its SDK runner is parked",
        discussion: """
        Behind the threads.settle trial flag (crow#1827), and refused while it \
        is off. Settled is not a status: the session stays active, paused or in \
        review, and keeps its worktree, branch, terminals and links. In the web \
        sidebar it leaves Active, In Review or Reviews for the collapsed Settled \
        section, and an SDK session's runner is parked as soon as no turn, \
        request, background task, armed wakeup, queued message or Crow prompt \
        holds it.

        Any new turn (your message, MCP send_prompt, a Crow prompt such as a \
        failed check), a new approval or question, or crow unsettle-session \
        brings it back, and sets unsettled_at.

        Refused for the primary Manager, a job run, a completed or archived \
        session, and one waiting on an approval or question (answer it first). \
        Settling a settled session changes nothing (already_settled: true).

        Prints {ok, session_id, settled_at, unsettled_at, auto_settle, already_settled}.
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws { try validateUUID(session, label: "session UUID") }

    public func run() throws {
        printJSON(try rpc("settle-session", params: ["session_id": .string(session)]))
    }
}

/// `crow unsettle-session --session <uuid>`: bring a settled session back.
public struct UnsettleSession: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "unsettle-session",
        abstract: "Bring a settled session back to its section",
        discussion: """
        Clears settled_at and sets unsettled_at (crow#1827). Auto-settle counts \
        the session's 7 idle days from then. Works with the threads.settle flag \
        off, so a session settled during a trial can always come back. A session \
        that isn't settled is left as it is (was_settled: false).

        Prints {ok, session_id, settled_at, unsettled_at, auto_settle, was_settled}.
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws { try validateUUID(session, label: "session UUID") }

    public func run() throws {
        printJSON(try rpc("unsettle-session", params: ["session_id": .string(session)]))
    }
}

/// `crow set-auto-settle --session <uuid> on|off`.
public struct SetAutoSettle: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set-auto-settle",
        abstract: "Let auto-settle act on a session (on), or keep it off it (off)",
        discussion: """
        With the threads.settle trial flag on, an active, paused or in-review \
        session settles itself once it has been idle for 7 days, counted from \
        the latest of its creation, its last prompt, its latest run's end and \
        its last unsettle. Never while an approval or question is open, a turn \
        or background task runs, Crow holds a prompt for it, or its PR is open \
        (crow#1827). off keeps auto-settle off this session; settling it by hand \
        still works. Stored with the flag off too, with a warning.

        Prints {ok, session_id, settled_at, unsettled_at, auto_settle}.
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String
    @Argument(help: ArgumentHelp("Whether auto-settle may settle the session", valueName: "on|off"))
    var state: String

    public init() {}

    /// `on` / `off`, or `true` / `false`; nil for anything else.
    static func enabled(_ raw: String) -> Bool? {
        switch raw.lowercased() {
        case "on", "true": true
        case "off", "false": false
        default: nil
        }
    }

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        guard Self.enabled(state) != nil else { throw ValidationError("state must be on or off") }
    }

    public func run() throws {
        let enabled = Self.enabled(state) ?? true
        printJSON(try rpc("set-auto-settle", params: ["session_id": .string(session), "enabled": .bool(enabled)]))
    }
}
