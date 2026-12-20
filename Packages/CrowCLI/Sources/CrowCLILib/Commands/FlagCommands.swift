import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

// Trial flags (crow#1810) as CLI verbs. A trial flag is a new behavior that
// runs for a week, then gets a keep-or-kill verdict from its owner. The flags
// are defined in code; `list` reads `flag-list`, `on`/`off`/`clear` write
// through `flag-set`, and `verdict` through `flag-verdict`. Settings →
// Experimental → Trials calls the same RPCs.

// MARK: - crow flag

public struct TrialFlag: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "flag",
        abstract: "Trial flags: one-week trials with an owner, a metric and a keep-or-kill verdict",
        discussion: """
        Each trial flag is defined in Crow's code, with an owner (a GitHub \
        handle), the metric the trial reports against, and a scope: global, or \
        perSession (sessions can override it). crow flag on starts a trial (7 \
        days unless --days says otherwise). Past its expiry with no verdict the \
        flag stays on and shows as needs_verdict here, in Settings → \
        Experimental → Trials and on the control room. crow flag verdict records \
        keep (leave it on) or kill (turn it off); either one means a follow-up \
        that deletes the flag. An unknown key is refused with the list of known \
        keys. See docs/trial-flags.md.
        """,
        subcommands: [FlagList.self, FlagOn.self, FlagOff.self, FlagClear.self, FlagVerdict.self]
    )

    public init() {}
}

/// The days `crow flag on --days` accepts, and the session id check.
func validateFlagArgs(days: Int?, session: String?) throws {
    if let days, !ExperimentFlags.dayRange.contains(days) {
        throw ValidationError(
            "--days must be \(ExperimentFlags.dayRange.lowerBound) to \(ExperimentFlags.dayRange.upperBound) (got \(days))")
    }
    if let session {
        try validateUUID(session, label: "session UUID")
        if days != nil {
            throw ValidationError("--days starts a global trial; a --session override has none")
        }
    }
}

public struct FlagList: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List every trial flag: owner, metric, scope, state, dates, days left, verdict",
        discussion: """
        state is off, on, needs_verdict (past expiry with no verdict: still on), \
        kept or killed. started_at and expires_at are null while off. days_left \
        is whole days to expiry, 0 once past. waiting is true when the flag needs \
        a person: it needs a verdict, or expires within 2 days. overrides lists \
        the sessions that override a perSession flag. earlier_verdicts lists the \
        verdicts on earlier trials that crow flag on or off replaced, oldest \
        first: they never change whether the flag is on, and the control room \
        still records them in Corveil.
        """
    )

    public init() {}

    public func run() throws {
        printJSON(try rpc("flag-list"))
    }
}

public struct FlagOn: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "on",
        abstract: "Start or restart a trial, or turn a flag on for one session",
        discussion: """
        Without --session: starts a trial now, for 7 days unless --days says \
        otherwise (1 to 30). On a flag that already ran, this is a new trial \
        with no verdict; a verdict the last trial had moves to earlier_verdicts. \
        With --session: that session \
        overrides a perSession flag to on, whatever the global state, until \
        crow flag clear. A killed flag can't be turned on in a session.
        """
    )

    @Argument(help: "The flag's key, such as threads.idlePark (crow flag list)")
    var key: String

    @Option(name: .customLong("days"), help: "How long the trial runs, in days (1 to 30, default 7)")
    var days: Int?

    @Option(name: .customLong("session"), help: "Turn it on for this session only (session UUID)")
    var session: String?

    public init() {}

    public func validate() throws { try validateFlagArgs(days: days, session: session) }

    func params() -> [String: JSONValue] {
        var params: [String: JSONValue] = ["key": .string(key), "enabled": .bool(true)]
        if let days { params["days"] = .int(days) }
        if let session { params["session_id"] = .string(session) }
        return params
    }

    public func run() throws { printJSON(try rpc("flag-set", params: params())) }
}

public struct FlagOff: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "off",
        abstract: "Turn a flag off and end its trial, or turn it off for one session",
        discussion: """
        Without --session: off for every session that doesn't override it, and \
        the trial ends; a verdict already given moves to earlier_verdicts. To \
        end a trial with a record, use crow flag verdict <key> kill instead. \
        With --session: \
        that session overrides a perSession flag to off until crow flag clear.
        """
    )

    @Argument(help: "The flag's key (crow flag list)")
    var key: String

    @Option(name: .customLong("session"), help: "Turn it off for this session only (session UUID)")
    var session: String?

    public init() {}

    public func validate() throws { try validateFlagArgs(days: nil, session: session) }

    func params() -> [String: JSONValue] {
        var params: [String: JSONValue] = ["key": .string(key), "enabled": .bool(false)]
        if let session { params["session_id"] = .string(session) }
        return params
    }

    public func run() throws { printJSON(try rpc("flag-set", params: params())) }
}

public struct FlagClear: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "clear",
        abstract: "Remove one session's override, so it follows the global state again"
    )

    @Argument(help: "The flag's key (crow flag list)")
    var key: String

    @Option(name: .customLong("session"), help: "The session whose override to remove (session UUID)")
    var session: String

    public init() {}

    public func validate() throws { try validateFlagArgs(days: nil, session: session) }

    func params() -> [String: JSONValue] {
        ["key": .string(key), "clear": .bool(true), "session_id": .string(session)]
    }

    public func run() throws { printJSON(try rpc("flag-set", params: params())) }
}

extension ExperimentVerdict: ExpressibleByArgument {}

public struct FlagVerdict: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "verdict",
        abstract: "Record a trial's verdict: keep (leave it on) or kill (turn it off)",
        discussion: """
        The flag must have a trial (crow flag on). A later verdict on the same \
        trial replaces this one. --by defaults to the connected Corveil user's \
        name, else this machine's user. /crow-record-decisions copies each \
        verdict into Corveil as a Decision (the control room runs it).
        """
    )

    @Argument(help: "The flag's key (crow flag list)")
    var key: String

    @Argument(help: "keep or kill")
    var verdict: ExperimentVerdict

    @Option(name: .customLong("note"), help: "Why, in a sentence or two (recorded with the verdict)")
    var note: String?

    @Option(name: .customLong("by"), help: "Who decided, as a display name (default: the Corveil user, else you)")
    var by: String?

    public init() {}

    func params() -> [String: JSONValue] {
        var params: [String: JSONValue] = ["key": .string(key), "verdict": .string(verdict.rawValue)]
        if let note { params["note"] = .string(note) }
        if let by { params["by"] = .string(by) }
        return params
    }

    public func run() throws { printJSON(try rpc("flag-verdict", params: params())) }
}
