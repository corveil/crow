import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

// Second-PR offers (crow#1833, the threads.children trial) as CLI verbs. An
// offer is an open PR a live work session opened that no session watches:
// linked as custom, opened from a worktree other than the session's primary,
// or skipped by `add-link --type pr`. `list` reads `pr-offer-list`; `dismiss`
// writes `pr-offer-dismiss`. Accepting one is `crow spawn-child --pr <url>`.
// The web Inbox's offer cards call the same RPCs.

// MARK: - crow pr-offer

public struct PROfferCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "pr-offer",
        abstract: "Second PRs a session opened that no session watches (threads.children trial)",
        discussion: """
        One session, one PR: Crow's automation watches one PR per session. \
        While the threads.children trial is on, crowd looks at your open PRs \
        on each poll and offers each one that a live work session opened but \
        no session holds as its pr link: the session links it as custom, its \
        branch is checked out in one of the session's worktrees other than \
        the primary, or the session's add-link --type pr was skipped for it. \
        A link the agent only mentioned (a secondary link) doesn't count, nor \
        does a fork's PR.

        Each offer shows in the Inbox as "PR #N in owner/repo isn't watched". \
        Accept one with crow spawn-child --parent <session> --pr <url>: a child \
        session takes the PR (and the worktree it is checked out in) and \
        watches it, and crowd tells the session's agent if its worktree was \
        taken over. Dismiss one with crow pr-offer dismiss when it isn't \
        separate work; that PR is never offered to that session again. With \
        crow automation set --children-auto-adopt true, crowd spawns the child \
        without offering.
        """,
        subcommands: [PROfferList.self, PROfferDismiss.self]
    )

    public init() {}
}

public struct PROfferList: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List the open second-PR offers, oldest first",
        discussion: """
        Each offer has session_id, session_name, url, number, repo, branch, \
        since and reasons: custom_link (the session links it as custom), \
        worktree (its branch is checked out in a non-primary worktree of the \
        session) and add_link_skip (add-link --type pr skipped it). flag_on \
        says whether the threads.children trial is on; while it is off there \
        are no offers. The same offers ride on each list-sessions row as \
        pr_offers.
        """
    )

    @Option(name: .long, help: "Only this session's offers (session UUID)") var session: String?

    public init() {}

    public func validate() throws {
        if let session { try validateUUID(session, label: "session UUID") }
    }

    func params() -> [String: JSONValue] {
        var params: [String: JSONValue] = [:]
        if let session { params["session_id"] = .string(session) }
        return params
    }

    public func run() throws { printJSON(try rpc("pr-offer-list", params: params())) }
}

public struct PROfferDismiss: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "dismiss",
        abstract: "Say a second PR isn't separate work: never offer it to this session again",
        discussion: """
        Records the PR (by owner/repo and number, so another spelling of the \
        URL matches) on the session, and its offer goes at once. Dismissing a \
        PR twice changes nothing (already_dismissed). Works with the trial \
        off too. To give the PR its own session instead, run crow spawn-child \
        --parent <session> --pr <url>.
        """
    )

    @Option(name: .long, help: "The session the offer is for (session UUID)") var session: String
    @Option(name: .long, help: "The pull request's URL") var url: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        if url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--url must be the pull request's URL.")
        }
    }

    func params() -> [String: JSONValue] {
        ["session_id": .string(session), "url": .string(url.trimmingCharacters(in: .whitespacesAndNewlines))]
    }

    public func run() throws { printJSON(try rpc("pr-offer-dismiss", params: params())) }
}
