import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

// MARK: - Session merge modes (crow#1817)

/// `crow merge-gate --pr <url>`: the one merge gate's answer for a PR.
public struct MergeGateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "merge-gate",
        abstract: "Say whether Crow's automation may merge a PR now, and if not, why",
        discussion: """
        Reads the PR fresh and writes nothing. This is the gate the auto-merge \
        watcher, Merge PR and the CI queue share (crow#1817): open, not a draft, \
        crow:merge, MERGEABLE, checks passing, CLEAN, and the review rule. The \
        review rule is an approval, or, in a repo on a merge-without-review list \
        (and with the session.autonomy flag on, or the repo's GitHub auto-merge \
        off), an empty review decision with at least one check, no standing \
        change request and, in a self-review repo, a passing crow/review. A PR \
        whose session is full-stop never passes.

        Prints {pass, reasons, codes, review: {pass, rule, reasons}} plus the PR, \
        its session and that session's merge mode (autonomy, autonomy_source).
        """
    )

    @Option(name: .long, help: "The PR URL") var pr: String

    public init() {}

    public func validate() throws {
        guard pr.hasPrefix("https://"), SessionAutonomy.prRepoSlug(fromURL: pr) != nil else {
            throw ValidationError("--pr must be a PR URL: https://github.com/<owner>/<repo>/pull/<n>")
        }
    }

    public func run() throws {
        // One GitHub read.
        printJSON(try rpc("merge-gate", params: ["pr": .string(pr)], timeoutSeconds: 60))
    }
}

/// `crow set-autonomy --session <uuid> send|stop|clear`.
public struct SetAutonomy: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set-autonomy",
        abstract: "Set a session's merge mode: full-send, full-stop, or clear",
        discussion: """
        Behind the session.autonomy trial flag (crow#1817); the mode is stored \
        either way, and a warning says when the flag is off for the session.

        send (full-send): once the session's PR is ready for review (not a \
        draft), Crow adds crow:merge itself, and merges it only when the merge \
        gate passes (crow merge-gate).

        stop (full-stop): Crow never merges the PR. add-merge-label is refused \
        and the watcher skips it; a person merges it with Merge PR. Setting it \
        takes crow:merge off the PR and turns off GitHub auto-merge Crow armed. \
        On pushback, the agent runs crow mark-wip.

        clear: no mode of its own. A session with no ticket is then full-stop \
        (full-send in a repo its workspace lists with --full-send-repo); one \
        with a ticket keeps the crow:merge label rule.

        The response carries the mode in force (autonomy, autonomy_source) and, \
        when there is one, its seed: the text that tells the session's agent \
        what the mode means for it. crowd gives the seed to the agent itself, \
        so there is nothing to pass on; seed_delivery says what became of it \
        (sent, held, pending, or given when the agent already has it).

        Run inside a session, it sets that session's own mode only to stop: \
        loosening it is the operator's call.
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String
    @Argument(help: ArgumentHelp("The mode", valueName: "send|stop|clear")) var mode: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        guard mode.lowercased() == "clear" || SessionAutonomy(argument: mode) != nil else {
            throw ValidationError("mode must be one of: send, stop, clear")
        }
    }

    /// The `set-autonomy` payload. Run inside a Crow session, it names that
    /// session as `from_session`: crowd refuses a session loosening its own
    /// mode.
    func sentParams(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "session_id": .string(session),
            "autonomy": SessionAutonomy(argument: mode).map { .string($0.rawValue) } ?? .null,
        ]
        if let caller = callerSession(environment) { params["from_session"] = caller }
        return params
    }

    public func run() throws {
        // Turning full-stop can call the provider twice (label, auto-merge).
        printJSON(try rpc("set-autonomy", params: sentParams(), timeoutSeconds: 60))
    }
}

/// `crow mark-wip --session <uuid>`: full-stop's pushback mechanics.
public struct MarkWIP: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "mark-wip",
        abstract: "Turn the session's PR into a draft titled \"WIP: …\" (on pushback)",
        discussion: """
        Behind the session.autonomy trial flag (crow#1817). The agent decides \
        what counts as pushback and runs this once; crowd does the rest: the PR \
        becomes a draft and its title gets "WIP: " in front. A PR already a \
        draft, or already titled "WIP:", is left as it is, so running it again \
        changes nothing (made_draft and retitled are then false).
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws { try validateUUID(session, label: "session UUID") }

    public func run() throws {
        printJSON(try rpc("mark-wip", params: ["session_id": .string(session)], timeoutSeconds: 60))
    }
}
