import ArgumentParser
import CrowIPC
import Foundation

// MARK: - The SDK message queue (crow#1631)

/// `crow queue <subcommand>`: the messages queued for an SDK session's next
/// turns, which crowd holds and sends in order.
public struct Queue: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "queue",
        abstract: "List, remove or send an SDK session's queued messages",
        discussion: """
            A message sent to an SDK session with crow send --queue (or queued in the web \
            view) waits in crowd's queue for the session. When a turn ends normally crowd \
            sends the first queued message as the next turn. After a Stop, a Force stop or \
            a failed turn the queue is paused ("paused": true) and nothing starts on its \
            own: send a message, or crow queue send-now, to go on.
            """,
        subcommands: [QueueList.self, QueueRemove.self, QueueSendNow.self])

    public init() {}
}

public struct QueueList: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List an SDK session's queued messages, in the order they go")
    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        printJSON(try rpc("queue-list", params: ["session_id": .string(session)]))
    }
}

public struct QueueRemove: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "remove",
        abstract: "Take a message out of an SDK session's queue",
        discussion: """
            Prints the queue after it, with "removed" and the message taken out ("entry"). \
            Removing a message that is no longer queued (sent or removed already) prints \
            "removed": false and exits 0.
            """)
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "The queued message's id (crow queue list)") var id: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        try validateUUID(id, label: "queued message id")
    }

    public func run() throws {
        printJSON(try rpc("queue-remove", params: ["session_id": .string(session), "id": .string(id)]))
    }
}

public struct QueueSendNow: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "send-now",
        abstract: "Send a queued message now",
        discussion: """
            Sends the message (the first queued one without --id) into the running turn, \
            as a steer, or as a new turn when none is running, and lifts a pause. Prints \
            the queue after it, with "sent" and "mode" (steer or queue). A message that is \
            no longer queued prints "sent": false and exits 0. Refused while the agent \
            waits on an approval or a question.
            """)
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "The queued message's id (default: the first)") var id: String?

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        if let id { try validateUUID(id, label: "queued message id") }
    }

    public func run() throws {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if let id { params["id"] = .string(id) }
        printJSON(try rpc("queue-send-now", params: params))
    }
}

// MARK: - Model, effort and permission mode (crow#1631)

public struct GetAgentOptions: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "get-agent-options",
        abstract: "Show the model, effort and permission mode an SDK session runs with",
        discussion: """
            Also lists what it can change to: "models" (each with its effort levels and \
            whether it has Auto mode), "effort_levels" for the current model, and \
            "permission_modes". The models are the ones this session's Claude Code offers \
            ("catalog": "live"), read from its runner: reading never starts the session's \
            Claude Code. Until this session's list is known, another session's is shown \
            ("cached"); with neither the list is empty ("none"). "model_default" and \
            "effort_default" are true when none was chosen: "model" and "effort" are then the \
            defaults in effect, null when not known. "auto_per_model" is false when Auto doesn't depend on \
            the model (Codex, whose Auto is its own reviewer). "context_window" is the current \
            model's window in tokens.
            """)
    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        printJSON(try rpc("get-agent-options", params: ["session_id": .string(session)]))
    }
}

public struct SetAgentOptions: ParsableCommand {
    static let modes = ["default", "acceptEdits", "auto"]

    public static let configuration = CommandConfiguration(
        commandName: "set-agent-options",
        abstract: "Change an SDK session's model, effort, permission mode or ultracode",
        discussion: """
            The session keeps the change, so every later start, restart or recovery of its \
            runner uses it. The running agent gets it now when no turn runs ("applied": \
            "now"), or when the running turn ends ("after_turn"); with no runner it applies \
            at the next start ("next_start"). --permission-mode is default (Supervised), \
            acceptEdits (Auto-accept edits) or auto (Auto; on Claude Code, on models that have it; \
            OpenCode and Antigravity have none). Grok Build has only default. \
            --effort is a level of the session's agent: Claude Code's low, medium, high, xhigh \
            or max, Codex's none, minimal, low, medium, high or xhigh, a variant of the \
            OpenCode model, or one the Grok or Antigravity model lists. Another level, a model this session's agent doesn't offer, an effort level the model doesn't \
            support, or Auto on a model without it, is refused. When that list isn't known \
            (the session's Claude Code isn't running and hasn't reported it), the change is \
            saved unchecked: "checked" is false and "warning" says so. --model default and \
            --effort default go back to Claude Code's default model and the model's default \
            effort. A new model keeps the session's effort only when its list shows the model \
            offers it; otherwise the effort goes back to the default and "note" says so. \
            "permission_mode" in the output is the mode Claude Code reports. \
            --ultracode turns Claude Code's standing workflow orchestration on or off, which \
            can use many more tokens. It needs the agent running, is not kept, and is off \
            again once the session's runner stops.
            """)
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Model id (get-agent-options lists them), or default") var model: String?
    @Option(name: .long, help: "Effort: a level of the session's agent (above), or default") var effort: String?
    @Option(name: .customLong("permission-mode"), help: "default, acceptEdits or auto")
    var permissionMode: String?
    @Option(name: .long, help: "true or false: Claude Code's ultracode, while its runner lasts") var ultracode: Bool?

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        if model == nil, effort == nil, permissionMode == nil, ultracode == nil {
            throw ValidationError("Give at least one of --model, --effort, --permission-mode or --ultracode.")
        }
        if let model, model.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("--model must not be empty.")
        }
        // The levels depend on the session's agent, which only crowd knows:
        // it refuses a level that agent lacks, naming its levels (crow#1872).
        if let effort, effort.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("--effort must not be empty.")
        }
        if let permissionMode, !Self.modes.contains(permissionMode) {
            throw ValidationError("--permission-mode must be one of: \(Self.modes.joined(separator: ", ")).")
        }
    }

    var params: [String: JSONValue] {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if let model { params["model"] = .string(model) }
        if let effort { params["effort"] = .string(effort) }
        if let permissionMode { params["permission_mode"] = .string(permissionMode) }
        if let ultracode { params["ultracode"] = .bool(ultracode) }
        return params
    }

    public func run() throws {
        printJSON(try rpc("set-agent-options", params: params))
    }
}
