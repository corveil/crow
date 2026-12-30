import ArgumentParser
import CrowIPC
import Foundation

// MARK: - Session Lifecycle Commands (#816)

/// The session row/menu actions from the web UI, as `crow` verbs.
///
/// Each maps 1:1 onto the RPC method of the same name, so the CLI and the
/// browser drive a session through its lifecycle by exactly the same path.
/// Preconditions (linked ticket, linked PR, not a Manager without a PR) are enforced
/// server-side — the browser hides the menu items instead, which a CLI can't do.
///
/// `complete-session` / `set-session-active` write session status only. To move
/// the *provider's* board for those, use `crow transition-ticket --to …`.
/// `mark-in-review` moves the board itself (#876).

/// Move a session to In Review.
public struct MarkInReview: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "mark-in-review",
        abstract: "Move a session to In Review",
        discussion: """
        Moves the session's linked ticket to In Review on the provider's board \
        (GitHub Projects, Jira workflow), then sets the session's status. \
        Requires a linked ticket (attach one with `crow set-ticket --url …`).

        Fails without moving the session if the board transition fails. When the \
        provider has no In Review status to move to — GitLab, or a board whose \
        column isn't named "In Review" — the session still moves and the result \
        carries an additive `warning` saying the ticket did not.
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws { try validateUUID(session, label: "session UUID") }

    public func run() throws {
        printJSON(try rpc("mark-in-review", params: ["session_id": .string(session)]))
    }
}

/// Mark a session complete.
public struct CompleteSession: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "complete-session", abstract: "Mark a session completed")

    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws { try validateUUID(session, label: "session UUID") }

    public func run() throws {
        printJSON(try rpc("complete-session", params: ["session_id": .string(session)]))
    }
}

/// Reopen a session — the inverse of `complete-session`.
public struct SetSessionActive: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set-session-active", abstract: "Return a session to active")

    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws { try validateUUID(session, label: "session UUID") }

    public func run() throws {
        printJSON(try rpc("set-session-active", params: ["session_id": .string(session)]))
    }
}

/// Close the session's linked issue on the provider, then complete the session.
public struct MarkIssueDone: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "mark-issue-done",
        abstract: "Close the session's linked issue and complete the session",
        discussion: """
        GitHub/GitLab close the issue; Jira transitions it to the \
        mapped done status. On success the session flips to completed. \
        Requires a linked ticket and a provider-configured daemon.
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws { try validateUUID(session, label: "session UUID") }

    public func run() throws {
        // Round-trips to the provider (gh / glab / Jira), so allow past the
        // default 30s — same reasoning as `crow job run`.
        printJSON(try rpc(
            "mark-issue-done", params: ["session_id": .string(session)], timeoutSeconds: 60))
    }
}

/// Set the session's PR to Ship and add the `crow:merge` label now.
public struct AddMergeLabel: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "add-merge-label",
        abstract: "Set the session's PR to Ship and add crow:merge, unless it has ci:full",
        discussion: """
        The same setting as `crow set-autonomy --session <uuid> ship`, with the \
        label put on the PR right away. Requires a linked PR (attach one with \
        `crow add-link --type pr --url …`) and a provider whose backend supports \
        labels.

        The setting is stored even when the auto-merge watcher is off. In that \
        case the response carries an additional `warning` field explaining why \
        nothing will merge; `ok` is still true, because the label did land.

        Run inside a session, it is refused for that session's own PR unless the \
        PR is already set to Ship: loosening the setting is the operator's call.
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws { try validateUUID(session, label: "session UUID") }

    /// The `add-merge-label` payload. Run inside a Crow session, it names that
    /// session as `from_session`, as `set-autonomy` does.
    func sentParams(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: JSONValue] {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if let caller = callerSession(environment) { params["from_session"] = caller }
        return params
    }

    public func run() throws {
        printJSON(try rpc("add-merge-label", params: sentParams(), timeoutSeconds: 60))
    }
}

/// Clear the auto-merge watcher's latches on the session's PR and re-evaluate
/// it now (CROW-1793).
public struct RetryAutoMerge: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "retry-auto-merge",
        abstract: "Retry auto-merge on the session's PR after its blocker is fixed",
        discussion: """
        Crow's auto-merge watcher stops trying a PR it can't merge (a failed \
        merge, no Crow-Session trailer, \
        an update-branch that already ran at this commit) and remembers that \
        until crowd restarts. Once the blocker is fixed, this clears what the \
        watcher remembers about the PR and re-evaluates it now, on a fresh \
        fetch, with every merge gate applied again.

        The response lists what was cleared (`cleared`), the attempt the \
        re-evaluation started (`dispatch`: none, updateBranch or \
        directMerge), and the verdict before and after (`previous_state`, \
        `auto_merge_state`). A `warning` means nothing will merge the PR: the \
        watcher is off, or the same block came back. Refused for review \
        sessions, sessions and Managers without a linked PR, and while an \
        attempt is running on the PR.
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws { try validateUUID(session, label: "session UUID") }

    public func run() throws {
        // A targeted provider fetch, and possibly a merge call: past the default 30s.
        printJSON(try rpc(
            "retry-auto-merge", params: ["session_id": .string(session)], timeoutSeconds: 60))
    }
}
