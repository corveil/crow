import ArgumentParser
import CrowIPC
import Foundation

// MARK: - Metadata Commands

/// Set ticket metadata (URL, title, number, priority) for a session.
///
/// At least one of `--url`, `--title`, `--number`, or `--priority` must be provided.
public struct SetTicket: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "set-ticket", abstract: "Set ticket metadata")
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Ticket URL") var url: String?
    @Option(name: .long, help: "Ticket title") var title: String?
    @Option(name: .long, help: "Ticket number") var number: Int?
    @Option(name: .long, help: "Ticket priority: highest, high, medium, low, or lowest") var priority: String?

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        try validateSetTicketHasField(url: url, title: title, number: number, priority: priority)
        if let priority { try validateTicketPriority(priority) }
    }

    public func run() throws {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if let url { params["url"] = .string(url) }
        if let title { params["title"] = .string(title) }
        if let number { params["number"] = .int(number) }
        if let priority { params["priority"] = .string(priority) }
        let result = try rpc("set-ticket", params: params)
        printJSON(result)
    }
}

/// Set or clear the org-goal tag on a session (#696, ADR 0008 follow-up 8).
///
/// The tag marks which org goal/KPI the session's work ladders up to; it feeds
/// the session's alignment weight. Exactly one of `--goal` or `--clear` is
/// required.
public struct SetGoal: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "set-goal", abstract: "Set or clear the org-goal tag on a session")
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Org goal/KPI this session's work ladders up to") var goal: String?
    @Flag(name: .long, help: "Clear the org-goal tag") var clear: Bool = false

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        try validateSetGoal(goal: goal, clear: clear)
    }

    public func run() throws {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if let goal { params["goal"] = .string(goal) }
        if clear { params["clear"] = .bool(true) }
        let result = try rpc("set-goal", params: params)
        printJSON(result)
    }
}

/// Add a link to a session.
public struct AddLink: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "add-link", abstract: "Add a link to a session (idempotent for --type pr)")
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Link label") var label: String
    @Option(name: .long, help: "Link URL") var url: String
    @Option(name: .long, help: "Link type: ticket, pr, repo, custom") var type: String = "custom"
    @Flag(name: .long, help: "A page the session produced or pointed at (dashboard, docs, CI run): shown in the Artifacts strip, never read by automation. Always type custom.")
    var secondary = false

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        try validateLinkType(type)
        if secondary && type != "custom" {
            throw ValidationError("--secondary links are always type custom (got --type \(type))")
        }
    }

    public func run() throws {
        var params: [String: JSONValue] = [
            "session_id": .string(session),
            "label": .string(label),
            "url": .string(url),
            "type": .string(type),
        ]
        if secondary { params["role"] = .string("secondary") }
        let result = try rpc("add-link", params: params)
        printJSON(result)
    }
}

/// Transition a session's linked ticket to a pipeline status (CROW-529).
///
/// For Jira this consults the workspace's `jiraStatusMap` and transitions via the
/// Jira Cloud REST API; for GitHub it moves the Projects-v2 status. `setup.sh`
/// calls this at session start (`--to inProgress`) so a Jira work item leaves
/// Backlog — the GitHub-only mutation in `setup.sh` had no Jira equivalent.
public struct TransitionTicket: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "transition-ticket", abstract: "Transition a session's ticket to a pipeline status")
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Target status: inProgress, inReview, or done") var to: String

    public init() {}

    static let allowedStatuses = ["inProgress", "inReview", "done"]

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        let normalized = to.lowercased()
        guard Self.allowedStatuses.contains(where: { $0.lowercased() == normalized }) else {
            throw ValidationError("Invalid --to '\(to)' (expected one of: \(Self.allowedStatuses.joined(separator: ", ")))")
        }
    }

    public func run() throws {
        let result = try rpc("transition-ticket", params: [
            "session_id": .string(session),
            "to": .string(to),
        ])
        printJSON(result)
    }
}

/// Re-sync every Jira-backed session's ticket to the status implied by its Crow
/// session state (CROW-529) — one-shot remediation for tickets stuck in Backlog
/// because earlier sessions never transitioned them.
public struct ResyncJira: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "resync-jira", abstract: "Re-sync Jira ticket statuses from Crow session state")

    public init() {}

    public func run() throws {
        let result = try rpc("resync-jira")
        printJSON(result)
    }
}

/// List all links for a session.
public struct ListLinks: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list-links", abstract: "List links for a session")
    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        let result = try rpc("list-links", params: ["session_id": .string(session)])
        printJSON(result)
    }
}

/// Remove a link from a session, identified by its link ID (from `list-links`)
/// or its URL. There is no way to re-derive links for a live session, so this is
/// the only way to detach a stale link (e.g. a closed PR) without deleting the
/// whole session.
public struct RemoveLink: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "remove-link", abstract: "Remove a link from a session")
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Link ID (from list-links)") var id: String?
    @Option(name: .long, help: "Link URL (alternative to --id)") var url: String?

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        if let id { try validateUUID(id, label: "link ID") }
        guard id != nil || url != nil else {
            throw ValidationError("Provide --id or --url to identify the link to remove")
        }
    }

    public func run() throws {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if let id { params["link_id"] = .string(id) }
        if let url { params["url"] = .string(url) }
        let result = try rpc("remove-link", params: params)
        printJSON(result)
    }
}

/// Edit a session link's label, URL, type, pin or visibility in place, identified by its link ID
/// (from `list-links`) or its current URL. Only the fields provided change; the
/// URL selector and the new URL value are distinct flags (`--url` selects,
/// `--new-url` sets) so a link can be relabeled or re-pointed without a
/// remove-then-add round trip (#805).
public struct EditLink: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "edit-link", abstract: "Edit a link's label, URL, type, pin or visibility in place")
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Link ID (from list-links)") var id: String?
    @Option(name: .long, help: "Current link URL to match (alternative to --id)") var url: String?
    @Option(name: .long, help: "New label") var label: String?
    @Option(name: .long, help: "New URL") var newUrl: String?
    @Option(name: .long, help: "New link type: ticket, pr, repo, custom") var type: String?
    @Option(name: .long, help: "Pin a secondary link to the front of the Artifacts strip: true or false")
    var pinned: Bool?
    @Option(name: .long, help: "Hide a secondary link from the Artifacts strip (it is kept, so it isn't captured again): true or false")
    var hidden: Bool?

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        if let id { try validateUUID(id, label: "link ID") }
        guard id != nil || url != nil else {
            throw ValidationError("Provide --id or --url to identify the link to edit")
        }
        guard label != nil || newUrl != nil || type != nil || pinned != nil || hidden != nil else {
            throw ValidationError("At least one of --label, --new-url, --type, --pinned or --hidden is required")
        }
        // Reject blank writes: an empty label/URL would break URL-keyed
        // consumers (PR badge, review-session lookup). Mirrors add-link's
        // non-empty guard.
        if let label, label.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("--label must not be blank")
        }
        if let newUrl, newUrl.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("--new-url must not be blank")
        }
        if let type { try validateLinkType(type) }
    }

    public func run() throws {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if let id { params["link_id"] = .string(id) }
        if let url { params["url"] = .string(url) }
        if let label { params["label"] = .string(label) }
        if let newUrl { params["new_url"] = .string(newUrl) }
        if let type { params["type"] = .string(type) }
        if let pinned { params["pinned"] = .bool(pinned) }
        if let hidden { params["hidden"] = .bool(hidden) }
        let result = try rpc("edit-link", params: params)
        printJSON(result)
    }
}
