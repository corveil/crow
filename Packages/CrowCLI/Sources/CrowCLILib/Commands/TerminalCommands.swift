import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

// MARK: - Terminal Commands

/// Create a new terminal tab in a session.
public struct NewTerminal: ParsableCommand {
    // Not to be confused with `open-terminal`, which opens Terminal.app on the
    // host GUI rather than a tab inside Crow (CROW-818).
    public static let configuration = CommandConfiguration(commandName: "new-terminal", abstract: "Create a terminal tab inside Crow (tmux)")
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Working directory") var cwd: String
    @Option(name: .long, help: "Terminal name") var name: String?
    @Option(name: .long, help: "Command to run") var command: String?
    @Flag(name: .long, help: "Mark as managed Claude Code terminal") var managed: Bool = false

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        var params: [String: JSONValue] = [
            "session_id": .string(session),
            "cwd": .string(cwd),
        ]
        if let name { params["name"] = .string(name) }
        if let command { params["command"] = .string(command) }
        if managed { params["managed"] = .bool(true) }
        let result = try rpc("new-terminal", params: params)
        printJSON(result)
    }
}

/// List terminal tabs for a session.
public struct ListTerminals: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list-terminals", abstract: "List terminals for a session")
    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        let result = try rpc("list-terminals", params: ["session_id": .string(session)])
        printJSON(result)
    }
}

/// Close a terminal tab in a session.
public struct CloseTerminal: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "close-terminal", abstract: "Close a terminal tab in a session")
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Terminal UUID") var terminal: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        try validateUUID(terminal, label: "terminal UUID")
    }

    public func run() throws {
        let result = try rpc("close-terminal", params: [
            "session_id": .string(session),
            "terminal_id": .string(terminal),
        ])
        printJSON(result)
    }
}

/// Recreate a terminal whose tmux window has degraded scrollback (CROW-804).
/// Kills the stale window and rebuilds a fresh, correctly-configured one,
/// relaunching the agent (`claude --continue`). Destructive to the running
/// agent — the web UI confirms first; from the CLI the caller owns that choice.
public struct RecreateTerminal: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "recreate-terminal", abstract: "Recreate a terminal to restore full scrollback (CROW-804)")
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Terminal UUID") var terminal: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        try validateUUID(terminal, label: "terminal UUID")
    }

    public func run() throws {
        let result = try rpc("recreate-terminal", params: [
            "session_id": .string(session),
            "terminal_id": .string(terminal),
        ])
        printJSON(result)
    }
}

/// Open a managed agent terminal for a session that no longer has one
/// (CROW-1295) and resume the agent the way a recovered terminal does.
public struct RelaunchAgent: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "relaunch-agent",
        abstract: "Relaunch a session's agent into a new terminal (CROW-1295)"
    )
    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        let result = try rpc("relaunch-agent", params: ["session_id": .string(session)])
        printJSON(result)
    }
}

/// Rename a terminal tab.
public struct RenameTerminal: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "rename-terminal", abstract: "Rename a terminal tab")
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Terminal UUID") var terminal: String
    @Argument(help: "New name") var name: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        try validateUUID(terminal, label: "terminal UUID")
    }

    public func run() throws {
        let result = try rpc("rename-terminal", params: [
            "session_id": .string(session),
            "terminal_id": .string(terminal),
            "name": .string(name),
        ])
        printJSON(result)
    }
}

/// The Crow session this command runs in (`$CROW_SESSION_ID`), as a
/// `from_session` param: verbs that write to another session's agent name
/// their sender with it, so the target's attention record counts the write
/// as that session's, not the operator's (crow#1812). Nil outside a Crow
/// session, or when the variable isn't a UUID.
func callerSession(_ environment: [String: String]) -> JSONValue? {
    guard let raw = environment["CROW_SESSION_ID"]?.trimmingCharacters(in: .whitespaces),
          UUID(uuidString: raw) != nil else { return nil }
    return .string(raw)
}

/// Send text to a session's agent, or to a terminal tab.
public struct Send: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "send",
        abstract: "Send text to a session's agent, or to a terminal",
        discussion: """
            Without --terminal the text goes to the session's agent: typed into its agent \
            terminal, or, for a session on the SDK runtime, sent as one message (a trailing \
            newline is dropped; inner newlines stay in it). A message sent to an SDK session \
            while its agent works steers the running turn; --queue puts it in crowd's queue \
            for the session (crow queue list), which sends it as a next turn once the \
            running turn ends; after a Stop the queue waits until you send. When the agent is \
            idle and nothing is queued, either starts a turn. \
            Sending to an SDK session is refused while it waits on an approval or a question: \
            answer it with crow approve or crow answer-question. --terminal types into that \
            tmux terminal instead (a Shell tab, say). \
            --wait-ready waits until the session's agent is idle before sending, and fails \
            on timeout. An SDK session whose runner has stopped (a completed session left \
            idle, or one whose idle runner Crow parked) needs no wait: the send starts a new runner on the same conversation, \
            plain or with --queue. --wait-ack waits after the send until the agent picks the text up \
            (agent_state moves to working, or last_prompt_at changes) and reports \
            "accepted"; it exits non-zero with "accepted": false on timeout. Both wait on \
            the session's agent, so with --terminal it must be the agent terminal \
            (agent_terminal_id in get-session). \
            Sending to the agent of a session whose context is large and whose prompt \
            cache has expired (context.large and context.cache_expired in get-session) prints a \
            warning on stderr; the text is still sent and stdout is unchanged. \
            Text for a session's agent terminal is refused when the agent has exited and its \
            pane is back at a shell, since the shell would run it as a command; relaunch the \
            agent, or pass --allow-shell to type into the shell anyway. A bare agent launch \
            (e.g. "claude --continue": the binary and its flags, nothing else) is allowed into a shell. \
            Run inside a Crow session ($CROW_SESSION_ID set, as in a Manager), the send names that \
            session as its sender (from_session): the target's attention record (get-session \
            attention) counts it under session, not as one of the operator's touches.
            """)
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Terminal UUID to type into (default: the session's agent)")
    var terminal: String?
    @Flag(name: .long, help: "SDK sessions: queue the message for after the running turn, instead of steering it")
    var queue: Bool = false
    @Flag(name: .long, help: "Wait until the agent is idle and ready for input before sending")
    var waitReady: Bool = false
    @Flag(name: .long, help: "After sending, wait until the agent picks the text up and report \"accepted\"")
    var waitAck: Bool = false
    @Option(name: .long, help: "Seconds each wait may take (default 60, max 3600)")
    var timeout: Double = AgentWait.defaultTimeout
    @Flag(name: .long, help: "Type into an agent terminal even when its pane is at a shell (the agent exited)")
    var allowShell: Bool = false
    @Argument(help: "Text to send") var text: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        if let terminal { try validateUUID(terminal, label: "terminal UUID") }
        if queue, terminal != nil {
            throw ValidationError("--queue applies to a message for an SDK session's agent; drop --terminal.")
        }
        try AgentWait.validateTimeout(timeout)
    }

    /// The `send` params, with this process's environment.
    var params: [String: JSONValue] { params(environment: ProcessInfo.processInfo.environment) }

    /// The `send` params. Run inside a Crow session, the send names it as
    /// its sender (`from_session`, crow#1812).
    func params(environment: [String: String]) -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "session_id": .string(session),
            "text": .string(text),
        ]
        if let terminal { params["terminal_id"] = .string(terminal) }
        if queue { params["mode"] = .string("queue") }
        if allowShell { params["allow_shell"] = .bool(true) }
        if let caller = callerSession(environment) { params["from_session"] = caller }
        return params
    }

    public func run() throws {
        var before: AgentWait.Snapshot?
        if waitReady || waitAck {
            let snap = try AgentWait.fetch(session: session)
            try Self.checkWaitTarget(snap, terminal: terminal)
            before = snap
        }
        if waitReady {
            let outcome = try AgentWait.poll(
                timeout: timeout,
                fetch: { try AgentWait.fetch(session: session) },
                done: Self.readyToSend)
            guard case .reached(let snap) = outcome else {
                throw AgentWait.failure(outcome, waitingFor: "idle and ready for input", timeout: timeout)
            }
            before = snap
        }
        // Read before the send: once the agent starts the turn, the cache is
        // being rebuilt and `context` stops reading cold. Best effort: a
        // failed read never blocks the send, and a slow one waits 5s at most.
        let contextSnap = before ?? (try? rpc(
            "get-session", params: ["session_id": .string(session)], timeoutSeconds: 5
        )).map(AgentWait.Snapshot.init)
        // An SDK session whose runner was stopped (a completed session left
        // idle) starts it before the message goes (crow#1685).
        var result = try rpc("send", params: params, timeoutSeconds: Self.rpcTimeout)
        if let contextSnap, let message = ColdCacheWarning.message(for: contextSnap, terminal: terminal) {
            warn(message)
        }
        guard waitAck, let before else {
            printJSON(result)
            return
        }
        if Self.acceptedByRuntime(result) {
            // An SDK session's runner acked the message (crow#1623): it is in
            // the conversation, steering the turn or queued for the next.
            // There is no composer for it to sit in, so that ack is the
            // pick-up, and a busy agent needs no new last_prompt_at.
            let last = try? AgentWait.fetch(session: session)
            result["accepted"] = .bool(true)
            result["accepted_by"] = .string("runtime")
            result["agent_state"] = last?.agentState.map { .string($0) } ?? .null
            result["last_prompt_at"] = last?.lastPromptAt.map { .string($0) } ?? .null
            printJSON(result)
            return
        }
        let outcome = try AgentWait.poll(
            timeout: timeout,
            fetch: { try AgentWait.fetch(session: session) },
            done: { AgentWait.isAccepted($0, before: before) })
        let accepted: Bool
        let last: AgentWait.Snapshot?
        switch outcome {
        case .reached(let snap): accepted = true; last = snap
        case .exited(let snap), .timedOut(let snap): accepted = false; last = snap
        case .noAgent: accepted = false; last = nil
        }
        result["accepted"] = .bool(accepted)
        result["agent_state"] = last?.agentState.map { .string($0) } ?? .null
        result["last_prompt_at"] = last?.lastPromptAt.map { .string($0) } ?? .null
        printJSON(result)
        if !accepted {
            warn("the agent did not pick the text up within \(AgentWait.formatSeconds(timeout))s"
                 + " (agent_state=\(last?.agentState ?? "null")).")
            throw ExitCode.failure
        }
    }

    /// The `send` RPC's limit: a send to an SDK session whose runner stopped
    /// starts one first (crow#1685). Grok Build can take over two minutes to
    /// load (crow#2042): 8 s for the old runner to exit, 15 s to connect,
    /// 130 s for `start` and 30 s for the message (`AgentRuntimeSupervisor`'s
    /// `Timing`). The web client's table matches.
    static let rpcTimeout = 190

    /// `--wait-ready`'s condition: the agent is idle, or it is an SDK
    /// session whose runner has stopped, which the send itself starts on
    /// the same conversation (crow#1685). Waiting for that runner would
    /// read `exited` and fail before anything was sent.
    static func readyToSend(_ snap: AgentWait.Snapshot) -> Bool {
        snap.agentState == AgentReadinessState.idle.rawValue || snap.startsOnSend
    }

    /// The `send` result of a message the SDK runtime took: route `sdk` and
    /// the runtime's command id.
    static func acceptedByRuntime(_ result: [String: JSONValue]) -> Bool {
        result["route"]?.stringValue == "sdk" && result["command_id"]?.stringValue != nil
    }

    /// `--wait-ready` / `--wait-ack` read the session's agent, so they only
    /// mean something when the text goes to that agent. An SDK session's
    /// agent has no terminal (crow#1623): the text goes to it when no
    /// terminal is named.
    static func checkWaitTarget(_ snap: AgentWait.Snapshot, terminal: String?) throws {
        if snap.isSDK {
            guard terminal == nil else {
                throw ValidationError(
                    "The session's agent runs on the SDK runtime, not in a terminal. "
                    + "--wait-ready / --wait-ack wait on the agent, so send without --terminal.")
            }
            return
        }
        guard let agentTerminal = snap.agentTerminalID else {
            throw ValidationError("The session has no agent terminal, so --wait-ready / --wait-ack have no agent to wait on.")
        }
        guard let terminal else { return }
        guard agentTerminal.caseInsensitiveCompare(terminal) == .orderedSame else {
            throw ValidationError(
                "--terminal \(terminal) is not the session's agent terminal (\(agentTerminal)). "
                + "--wait-ready / --wait-ack wait on the agent, so send to its terminal.")
        }
    }
}
