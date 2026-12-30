import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

/// `crow webhook <subcommand>`: where a finished session's last reply is
/// posted (ADR 0054).
public struct WebhookCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "webhook",
        abstract: "Post an agent's last reply to Slack, Discord or a bot when it finishes",
        discussion: """
        crowd sends it, and the agent isn't told. It needs the trial \
        session.webhooks (`crow flag on session.webhooks`).

        `set` stores a webhook under a name. `route` says which one is used: \
        by default, for a workspace, for a repo, or for one session. The \
        nearest route wins and replaces the wider ones. A Manager follows only \
        a route of its own.
        """,
        subcommands: [
            WebhookList.self, WebhookSet.self, WebhookRemove.self, WebhookRoute.self, WebhookTest.self,
        ]
    )

    public init() {}
}

public struct WebhookList: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List the webhooks, their last delivery, and the routes",
        discussion: "Addresses and header values are never printed."
    )

    @Option(name: .long, help: "Also say where this session's reply goes, and which route decided")
    var session: String?

    public init() {}

    public func validate() throws {
        if let session { try validateUUID(session, label: "session UUID") }
    }

    public func run() throws {
        printJSON(try rpc("webhook-list", params: session.map { ["session_id": .string($0)] } ?? [:]))
    }
}

public struct WebhookSet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Add a webhook, or replace the one with this name",
        discussion: """
        Run it yourself, not through an agent: the address is a secret. It is \
        asked for without showing it, and so is the value of each --header. \
        With --stdin the first line is the address, and each further line a \
        header as 'Name: value'.

        The address is https://, or http:// to this machine. Replacing a \
        webhook replaces its headers too, and keeps its routes.
        """
    )

    @Argument(help: "A name for it: letters, digits, - and _")
    var name: String
    @Option(name: .long, help: "auto (by the address), json, slack or discord")
    var format: String = "auto"
    @Option(name: .long, help: "Name of a header to send, such as Authorization (repeatable)")
    var header: [String] = []
    @Flag(name: .long, help: "Read the address and headers from stdin")
    var stdin = false

    public init() {}

    public func validate() throws {
        guard WebhookRules.isValidName(name) else {
            throw ValidationError("The name must be 1 to 40 letters, digits, - or _, and not off or inherit.")
        }
        guard format == "auto" || WebhookFormat(rawValue: format) != nil else {
            throw ValidationError("--format must be auto, json, slack or discord.")
        }
        if stdin, !header.isEmpty {
            throw ValidationError("With --stdin, put headers on stdin as 'Name: value' lines.")
        }
    }

    public func run() throws {
        let input: WebhookInput
        if stdin {
            var lines: [String] = []
            while let line = readLine(strippingNewline: true) { lines.append(line) }
            input = try WebhookInput(lines: lines)
        } else {
            input = WebhookInput(
                url: try SecretArgs.prompted("Webhook address: "),
                headers: Dictionary(
                    try header.map { ($0, try SecretArgs.prompted("Value of \($0): ")) },
                    uniquingKeysWith: { _, last in last }))
        }
        printJSON(try rpc("webhook-set", params: [
            "name": .string(name), "format": .string(format), "url": .string(input.url),
            "headers": .object(input.headers.mapValues { .string($0) }),
        ]))
    }
}

/// What `crow webhook set` reads: never from the command line, which the shell
/// history and `ps` show.
struct WebhookInput: Equatable {
    var url: String
    var headers: [String: String]

    init(url: String, headers: [String: String]) {
        self.url = url
        self.headers = headers
    }

    init(lines: [String]) throws {
        let lines = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard let first = lines.first else { throw ValidationError("No address on stdin.") }
        url = first
        headers = [:]
        for (index, line) in lines.enumerated().dropFirst() {
            // Not quoted back: it may be a secret in the wrong shape.
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else {
                throw ValidationError("Line \(index + 1) on stdin isn't 'Name: value'.")
            }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces)] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
    }
}

public struct WebhookRemove: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "remove",
        abstract: "Remove a webhook",
        discussion: "Refused while a route uses it: its sessions would go to a wider route unnoticed."
    )

    @Argument(help: "The webhook's name")
    var name: String

    public init() {}

    public func run() throws {
        printJSON(try rpc("webhook-remove", params: ["name": .string(name)]))
    }
}

public struct WebhookRoute: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "route",
        abstract: "Choose the webhook for everything, a workspace, a repo or a session",
        discussion: """
        Give a webhook's name, off to send nothing, or inherit to drop the \
        route and follow the next wider one: session, repo, workspace, default.
        """
    )

    @Argument(help: "A webhook's name, off or inherit")
    var to: String
    @Flag(name: .long, help: "Every session no other route covers")
    var `default` = false
    @Option(name: .long, help: "A workspace, by name or UUID")
    var workspace: String?
    @Option(name: .long, help: "A repo, as owner/repo")
    var repo: String?
    @Option(name: .long, help: "One session, by UUID")
    var session: String?

    public init() {}

    public func validate() throws {
        let given = (self.default ? 1 : 0) + [workspace, repo, session].compactMap { $0 }.count
        guard given == 1 else {
            throw ValidationError("Give exactly one of --default, --workspace, --repo or --session.")
        }
        if let session { try validateUUID(session, label: "session UUID") }
    }

    public func run() throws {
        var params: [String: JSONValue] = ["to": .string(to)]
        if self.default { params["default"] = .bool(true) }
        if let workspace { params["workspace"] = .string(workspace) }
        if let repo { params["repo"] = .string(repo) }
        if let session { params["session_id"] = .string(session) }
        printJSON(try rpc("webhook-route", params: params))
    }
}

public struct WebhookTest: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "test",
        abstract: "Send a sample message to a webhook",
        discussion: "It is sent with the trial off too, and tried once."
    )

    @Argument(help: "The webhook's name")
    var name: String

    public init() {}

    public func run() throws {
        printJSON(try rpc("webhook-test", params: ["name": .string(name)]))
    }
}
