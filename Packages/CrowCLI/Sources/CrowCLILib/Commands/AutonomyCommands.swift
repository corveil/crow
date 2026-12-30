import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

// MARK: - The merge setting (crow#1817, crow#1977)

/// `crow merge-gate --pr <url>`: the one merge gate's answer for a PR.
public struct MergeGateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "merge-gate",
        abstract: "Say whether Crow's automation may merge a PR now, and if not, why",
        discussion: """
        Reads the PR fresh and writes nothing. This is the gate Crow's own merges, \
        Merge PR and the CI queue share: open, not a draft, crow:merge, \
        MERGEABLE, checks passing, CLEAN, and the review rule. The review rule is \
        an approval of the current head, or, in a repo on a merge-without-review \
        list, an empty review decision with at least one check, no standing \
        change request and, in a self-review repo, a passing crow/review. A PR \
        set to Ask me or Hold never passes.

        Prints {pass, reasons, codes, review: {pass, rule, reasons}} plus the PR, \
        its session and that session's merge setting (autonomy, autonomy_source).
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

/// `crow set-autonomy --session <uuid> ship|ask|hold|clear`.
public struct SetAutonomy: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set-autonomy",
        abstract: "Set who merges a session's PR: ship, ask or hold",
        discussion: """
        The one merge setting per PR (crow#1977). The crow:merge label on the PR \
        mirrors it: adding the label on GitHub sets ship, removing it sets ask.

        ship: Crow merges the PR once it is approved, its checks pass and the \
        merge gate has nothing else against it (crow merge-gate). Crow puts \
        crow:merge on it, except while it has ci:full, when the label would \
        run its full suite again.

        ask (Ask me): Crow never merges it on its own. Once it is approved, the \
        session shows as needing you, with Ship and Hold buttons.

        hold: Crow leaves the PR alone: no merge, no branch update for being \
        behind, no full test suite (ci:full comes off), and no place in the CI \
        queue. You can still press Merge PR.

        clear: back to the setting the session starts with. That is ask, unless \
        the workspace sets another (crow workspace edit --default-merge), or lists \
        the repo with --ship-repo and the session has no ticket. A Manager's PR \
        always starts as ask.

        A Manager has a setting while it has a PR linked (crow add-link --type \
        pr); without one it is refused. Review sessions have none.

        The older words still work: send and full-send mean ship, stop and \
        full-stop mean hold.

        The response carries the setting in force (autonomy, autonomy_source) \
        and its seed: the text that tells the session's agent what the setting \
        means for it. crowd gives the seed to the agent itself, so there is \
        nothing to pass on; seed_delivery says what became of it (sent, held, \
        pending, or given when the agent already has it).

        Run inside a session, it can only tighten that session's own setting \
        (ship to ask to hold): loosening it is the operator's call.
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String
    @Argument(help: ArgumentHelp("The setting", valueName: "ship|ask|hold|clear")) var mode: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        guard mode.lowercased() == "clear" || SessionAutonomy(argument: mode) != nil else {
            throw ValidationError("the setting must be one of: ship, ask, hold, clear")
        }
    }

    /// The `set-autonomy` payload. Run inside a Crow session, it names that
    /// session as `from_session`: crowd refuses a session loosening its own
    /// setting.
    func sentParams(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "session_id": .string(session),
            "autonomy": SessionAutonomy(argument: mode).map { .string($0.rawValue) } ?? .null,
        ]
        if let caller = callerSession(environment) { params["from_session"] = caller }
        return params
    }

    public func run() throws {
        // Leaving Ship can call the provider three times (label, ci:full,
        // auto-merge).
        printJSON(try rpc("set-autonomy", params: sentParams(), timeoutSeconds: 60))
    }
}

/// `crow mark-wip --session <uuid>`: the pushback mechanics.
public struct MarkWIP: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "mark-wip",
        abstract: "Turn the session's PR into a draft titled \"WIP: …\" (on pushback)",
        discussion: """
        The agent decides \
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
