import ArgumentParser
import CrowIPC
import Foundation
import CrowCore

// MARK: - Session Commands

/// Create a new development session.
///
/// Returns the new session's UUID and name as JSON. Pass `--kind manager` to
/// create a Manager (orchestration) session with its own Claude Code terminal
/// running in the devRoot. The supplied name is used verbatim (the caller is
/// responsible for uniqueness — sessions are identified by UUID, not name).
/// Review and job sessions are created through their own setup flows, not here.
public struct NewSession: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "new-session",
        abstract: "Create a new session",
        discussion: """
            Run inside a Crow session, it sends $CROW_SESSION_ID as from_session, and \
            the new session records that session as its parent_session_id (crow \
            get-session). setup.sh runs it with the CROW_SESSION_ID of the agent that \
            ran /crow-workspace (crow start-work passes it on), so a work session a \
            Manager sets up records that Manager. A missing, stale or unknown \
            $CROW_SESSION_ID records none and is never an error.

            Exits 75 when crowd didn't answer (no connection, a timeout, or a \
            connection closed before the reply): the session may exist. Run it \
            again with the same --request-key to get that session, or to create \
            it if the first request never arrived.

            --model, --effort and --permission-mode are kept with the session and \
            used when crow start-agent starts it. They need the SDK runtime.
            """)
    @Option(name: .long, help: "Session name") var name: String
    @Option(name: .long, help: "Session kind: work (default) or manager") var kind: String?
    @Option(name: .long, help: "Agent kind (e.g. claude-code). Defaults to the configured default agent.")
    var agent: String?
    @Flag(name: .long, help: "Mark this as an exploration session (read/explain only; no build)")
    var explore: Bool = false
    @Flag(name: .long, help: "Mark this as the session that runs an epic's cascade (crow start-work --cascade)")
    var cascade: Bool = false
    @Option(name: .long, help: ArgumentHelp(
        "How the agent runs: terminal or sdk. Defaults to the configured runtime for work sessions.",
        discussion: "sdk needs the SDK runtime on (crow agents set --sdk-runtime true), a work session, and Claude "
            + "Code, Codex, OpenCode, Grok Build or Antigravity; an explicit sdk the session can't use is refused, and no session is created.",
        valueName: "terminal|sdk"))
    var runtime: String?
    @Option(name: .long, help: ArgumentHelp(
        "The session's merge setting: ship, ask (Ask me) or hold.",
        discussion: "Without it the session starts as ask, unless its workspace sets another default "
            + "(crow workspace edit --default-merge) or it has no ticket and its repo is listed with --ship-repo. "
            + "The older send and stop still work, and mean ship and hold.",
        valueName: "ship|ask|hold"))
    var autonomy: String?
    @Option(name: .long, help: ArgumentHelp(
        "A UUID you generate for this session, so the command can be repeated safely.",
        discussion: "A session already created with the key is returned as it is, and none is created.",
        valueName: "uuid"))
    var requestKey: String?

    @OptionGroup var tuning: AgentTuningOptions

    public init() {}

    public func validate() throws {
        if let requestKey, UUID(uuidString: requestKey) == nil {
            throw ValidationError("--request-key must be a UUID")
        }
        if let kind, !["work", "manager"].contains(kind) {
            throw ValidationError("kind must be one of: work, manager")
        }
        if let autonomy, SessionAutonomy(argument: autonomy) == nil {
            throw ValidationError("autonomy must be one of: ship, ask, hold")
        }
        if autonomy != nil, kind == "manager" {
            throw ValidationError("--autonomy is only valid for work sessions")
        }
        if explore, kind == "manager" {
            throw ValidationError("--explore is only valid for work sessions")
        }
        if cascade, kind == "manager" {
            throw ValidationError("--cascade is only valid for work sessions")
        }
        if cascade, explore {
            throw ValidationError("--cascade can't be combined with --explore")
        }
        if let runtime, !["terminal", "sdk"].contains(runtime) {
            throw ValidationError("runtime must be one of: terminal, sdk")
        }
        if runtime == "sdk", kind == "manager" {
            throw ValidationError("--runtime sdk is only valid for work sessions")
        }
        try tuning.check()
    }

    /// The `new-session` payload. Run inside a Crow session, it names that
    /// session as `from_session`, which crowd records as the new session's
    /// parent (crow#1820).
    func sentParams(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: JSONValue] {
        var params: [String: JSONValue] = ["name": .string(name)]
        if let kind { params["kind"] = .string(kind) }
        if let agent, !agent.isEmpty {
            params["agent_kind"] = .string(agent)
        }
        if explore { params["explore"] = .bool(true) }
        if cascade { params["cascade"] = .bool(true) }
        if let runtime { params["runtime"] = .string(runtime) }
        tuning.add(to: &params)
        if let mode = autonomy.flatMap(SessionAutonomy.init(argument:)) {
            params["autonomy"] = .string(mode.rawValue)
        }
        if let requestKey { params["request_key"] = .string(requestKey) }
        if let caller = callerSession(environment) { params["from_session"] = caller }
        return params
    }

    public func run() throws {
        printJSON(try rpcExitingOnNoAnswer("new-session", params: sentParams()))
    }
}

/// Start an SDK session's agent (#1622).
///
/// Starts the session's runner in its primary worktree, in the permission
/// mode a terminal launch would use, and sends the prompt as the first
/// message. A session that already has a conversation resumes it. The prompt
/// file is read here, so crowd never opens a path a caller names.
public struct StartAgent: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "start-agent",
        abstract: "Start an SDK session's agent with its first prompt",
        discussion: """
        For a session created with `crow new-session --runtime sdk` (or with the \
        SDK runtime as the configured default). The agent runs in the session's \
        primary worktree, in plan mode, or auto mode when Settings → Automation \
        launches new coder views in auto. A session that already has a \
        conversation resumes it by id (for Codex, its thread; for OpenCode, Grok Build and Antigravity, their session). Refused for a \
        terminal session, a session with no worktree, a session whose agent is \
        already running, a Codex, OpenCode, Grok Build or Antigravity session when this host's \
        codex, opencode, grok or agy is missing or too old or Crow's runner can't start it (the error \
        says which), and an Antigravity session in a workspace with a gateway. Returns \
        once the runner is up and, with a prompt, has accepted it; fails after \
        60 s (160 s for Grok Build, which can be slow to start, and 75 s for Antigravity), naming the step that didn't finish. Running it again after a \
        failure finishes that launch: the runner left without its first message \
        gets the prompt, once.
        """
    )
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .customLong("prompt-file"), help: "Read the first prompt from a file; '-' reads stdin")
    var promptFile: String?
    @Option(name: .long, help: "The first prompt's text") var prompt: String?

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        if promptFile != nil, prompt != nil {
            throw ValidationError("Pass --prompt-file or --prompt, not both.")
        }
    }

    public func run() throws {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if let text = try promptFile.map(JobScheduleArgs.readPromptText) ?? prompt {
            params["prompt"] = .string(text)
        }
        // crowd gives up after 60 s and names the step; wait past that so the
        // CLI prints crowd's error, not its own timeout.
        let result = try rpc("start-agent", params: params, timeoutSeconds: 190)
        printJSON(result)
    }
}

/// Rename an existing session.
public struct RenameSession: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "rename-session", abstract: "Rename a session")
    @Option(name: .long, help: "Session UUID") var session: String
    @Argument(help: "New name") var name: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        let result = try rpc("rename-session", params: ["session_id": .string(session), "name": .string(name)])
        printJSON(result)
    }
}

/// Switch to a session, making it the active selection in the app.
public struct SelectSession: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "select-session", abstract: "Switch to a session")
    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        let result = try rpc("select-session", params: ["session_id": .string(session)])
        printJSON(result)
    }
}

/// Record that the operator opened a session (#1621). An SDK session's
/// `unseen_completion` is true when its latest run completed after this, and
/// the week before an idle session moves to Later counts from it (crow#1987).
public struct MarkSessionVisited: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "mark-session-visited",
        abstract: "Record that a session was opened (clears an SDK session's unseen_completion)")
    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        let result = try rpc("mark-session-visited", params: ["session_id": .string(session)])
        printJSON(result)
    }
}

/// List all sessions.
public struct ListSessions: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list-sessions", abstract: "List all sessions")

    public init() {}

    public func run() throws {
        let result = try rpc("list-sessions")
        printJSON(result)
    }
}

/// Get detailed information about a session.
public struct GetSession: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "get-session",
        abstract: "Get session details",
        discussion: """
            Prints the session as JSON: its status, agent, ticket and timestamps, and \
            whether its agent takes input (agent_state, last_prompt_at, \
            agent_terminal_id). A session on the SDK runtime also carries its runtime \
            fields (pending_request, doing_now, background_tasks, ...). \
            docs/cli-reference.md describes every field.

            parent_session_id is the session that spawned this one, or null. crowd \
            records it once at creation: the session whose $CROW_SESSION_ID \
            new-session, create-manager, start-review, start-work or todo \
            explore|ticket sent as from_session, or the session crow mcp serve runs in \
            for an MCP spawn, when that session exists. The web UI, token and OAuth \
            MCP callers, and crowd's own automations record none. It never changes \
            afterwards, and stays when the parent is deleted.
            """)
    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        let result = try rpc("get-session", params: ["session_id": .string(session)])
        printJSON(result)
    }
}

/// Find the Crow session that ran an agent conversation (CROW-1476): the
/// reverse of `get-session`'s `agent_conversations`.
public struct FindSession: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "find-session",
        abstract: "Find the Crow session that ran an agent conversation, or that a request key created",
        discussion: """
            --agent-session takes the agent's own conversation id (a Claude Code \
            session id, a Codex thread id, a Cursor chat id, …): the full id, a \
            unique prefix of at least 4 characters, or a transcript path such as \
            ~/.claude/projects/<dir>/<id>.jsonl. Prints {session_id, name, status, \
            kind, agent_kind, conversation}. Fails when nothing matches or the \
            prefix matches more than one conversation.

            --request-key takes the key a crow new-session was given and prints \
            {request_key, session_id, name}, the last two null when no session \
            has it. Exits 75 when crowd didn't answer.
            """
    )
    @Option(name: .customLong("agent-session"), help: "Agent conversation id, unique prefix, or transcript path")
    var agentSession: String?
    @Option(name: .long, help: ArgumentHelp("The key crow new-session was given", valueName: "uuid"))
    var requestKey: String?

    public init() {}

    public func validate() throws {
        guard (agentSession == nil) != (requestKey == nil) else {
            throw ValidationError("Pass one of --agent-session and --request-key")
        }
        if let requestKey, UUID(uuidString: requestKey) == nil {
            throw ValidationError("--request-key must be a UUID")
        }
        guard agentSession.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true else {
            throw ValidationError("--agent-session must not be empty")
        }
    }

    public func run() throws {
        if let requestKey {
            printJSON(try rpcExitingOnNoAnswer("find-session", params: ["request_key": .string(requestKey)]))
        } else {
            printJSON(try rpc("find-session", params: ["agent_session": .string(agentSession ?? "")]))
        }
    }
}

/// Set the status of a session (active, paused, inReview, completed, archived).
public struct SetStatus: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set-status", abstract: "Set session status",
        discussion: """
            paused is an older name for setting a session aside: it snoozes the \
            session with no end time, as crow snooze-session --indefinitely \
            --wake-on review,checks,closed does. An open session keeps its status; a \
            completed or archived one is reopened as active. active ends a snooze.

            Archiving a session that has live children (sessions crow spawn-child \
            started from it, not completed or archived) leaves them running and says \
            so in a warning. --with-children archives them too; it goes with archived \
            only. Archiving a child never touches its parent.
            """)
    @Option(name: .long, help: "Session UUID") var session: String
    @Argument(help: "Status: active, paused, inReview, completed, archived") var status: String
    @Flag(name: .customLong("with-children"), help: "With archived: archive the session's live children too")
    var withChildren: Bool = false

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        try validateSessionStatus(status)
        if withChildren, status != "archived" {
            throw ValidationError("--with-children goes with archived: it archives the session's live children too.")
        }
    }

    var params: [String: JSONValue] {
        var params: [String: JSONValue] = ["session_id": .string(session), "status": .string(status)]
        if withChildren { params["with_children"] = .bool(true) }
        return params
    }

    public func run() throws {
        let result = try rpc("set-status", params: params)
        printJSON(result)
        if let warning = result["warning"]?.stringValue { warn(warning) }
    }
}

/// Lock or unlock a session, exempting it from (or restoring it to) the
/// retention cleanup reaper.
public struct SetLocked: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "set-locked", abstract: "Lock/unlock a session to protect it from auto-cleanup")
    @Option(name: .long, help: "Session UUID") var session: String
    @Argument(help: "Locked state: true or false") var locked: Bool

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        let result = try rpc("set-locked", params: ["session_id": .string(session), "locked": .bool(locked)])
        printJSON(result)
    }
}

/// Block or allow MCP writes into a session (CROW-1562, ADR 0019 CROW-1561
/// 3d). No MCP tool can change this; only this verb and the web UI.
public struct SetMCPWritesBlocked: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set-mcp-writes-blocked",
        abstract: "Block/allow MCP writes (send_prompt, answer_question, set_session_status, retry_auto_merge, set_merge_setting, start_work, explore_todo, ticket_todo) for a session",
        discussion: """
        With true, no MCP client can type into the session or change its \
        status or merge setting: send_prompt and answer_question \
        (sessions:prompt), set_session_status and retry_auto_merge \
        (sessions:status) and set_merge_setting (sessions:merge) refuse it. On the primary \
        Manager, start_work (sessions:spawn) refuses too, though \
        nothing is typed there: that is how you turn it off. On a Manager a Scratch item is linked to, \
        explore_todo and ticket_todo (sessions:spawn) refuse to point it at a \
        new brief. It doesn't touch `set-locked`, which only exempts a \
        session from auto-cleanup.
        """)
    @Option(name: .long, help: "Session UUID") var session: String
    @Argument(help: "Blocked state: true or false") var blocked: Bool

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        let result = try rpc(
            "set-mcp-writes-blocked", params: ["session_id": .string(session), "blocked": .bool(blocked)])
        printJSON(result)
    }
}

/// Deprecated alias for `set-locked` (renamed in CROW-573). Hidden from help but
/// still accepted so existing scripts keep working.
public struct SetPinned: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "set-pinned", abstract: "Deprecated alias for set-locked", shouldDisplay: false)
    @Option(name: .long, help: "Session UUID") var session: String
    @Argument(help: "Locked state: true or false") var pinned: Bool

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        let result = try rpc("set-locked", params: ["session_id": .string(session), "locked": .bool(pinned)])
        printJSON(result)
    }
}

/// Delete a session.
public struct DeleteSession: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "delete-session", abstract: "Delete a session")
    @Option(name: .long, help: "Session UUID") var session: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        // Mirrored in rpc.js. A large worktree that can't be renamed is removed
        // while this waits.
        let result = try rpc("delete-session", params: ["session_id": .string(session)], timeoutSeconds: 300)
        printJSON(result)
    }
}

/// Move an extra Manager above or below another in the left sidebar (CROW-1294).
///
/// The primary Manager (the well-known id, the nav pill) cannot be moved and
/// is not a valid `--before` / `--after` anchor. Pass exactly one of those.
/// A newly created extra Manager stays at the end of the extra-Manager rows
/// until this verb moves it. Work, job, and review rows are not part of the
/// order.
public struct ReorderManager: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "reorder-manager",
        abstract: "Move an extra Manager above or below another in the sidebar"
    )
    @Option(name: .long, help: "Extra Manager session UUID to move") var session: String
    @Option(name: .long, help: "Place it immediately before this extra Manager") var before: String?
    @Option(name: .long, help: "Place it immediately after this extra Manager") var after: String?

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        guard (before == nil) != (after == nil) else {
            throw ValidationError("Pass exactly one of --before or --after")
        }
        if let before { try validateUUID(before, label: "before UUID") }
        if let after { try validateUUID(after, label: "after UUID") }
    }

    public func run() throws {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if let before { params["before_id"] = .string(before) }
        if let after { params["after_id"] = .string(after) }
        let result = try rpc("reorder-manager", params: params)
        printJSON(result)
    }
}

/// Hand a session off to a different coding agent mid-flight (CROW-627).
///
/// Preserves session identity, worktree, branch, and ticket context. Tears
/// down the managed agent terminal and launches the target agent with a
/// handoff prompt. Conversation history does not transfer across agents.
public struct HandoffAgent: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "handoff-agent",
        abstract: "Switch a session to a different coding agent (e.g. when credits run out)"
    )
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Target agent kind (claude-code, cursor, codex, opencode, grok, antigravity, muse)")
    var agent: String
    @Option(name: .long, help: "Optional note for the incoming agent about where to resume")
    var note: String?

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        guard !agent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError("agent must be non-empty (claude-code, cursor, codex, opencode, grok, antigravity, or muse)")
        }
    }

    public func run() throws {
        var params: [String: JSONValue] = [
            "session_id": .string(session),
            "agent_kind": .string(agent),
        ]
        if let note, !note.isEmpty {
            params["note"] = .string(note)
        }
        let result = try rpc("handoff-agent", params: params)
        printJSON(result)
    }
}

/// Move a work session's conversation between the terminal and the SDK
/// runtime (crow#1624). The conversation id never changes: the new runtime
/// resumes it by id once the old one has stopped.
public struct SetRuntime: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set-runtime",
        abstract: "Switch a work session between the terminal and the SDK runtime, keeping its conversation",
        discussion: """
        Stops the session's agent on one runtime and resumes the same conversation by id on \
        the other. Refused (and nothing changes) for a session mid-turn unless --force is \
        given, for sessions other than a Claude Code or Codex work session, review or \
        Manager (OpenCode keeps each runtime's conversations in a database of its own, so \
        start a new session instead; Grok Build and Antigravity don't switch yet), for a session with no conversation to resume, for a Codex thread \
        recorded in another folder or under another model provider, for terminal when Codex \
        has archived the thread (run codex unarchive first), and for sdk while the SDK \
        runtime flag is off. Switching to the runtime the session already uses prints \
        changed:false.
        """
    )
    /// A switch can wait on an agent's exit, a runner that won't answer and a
    /// rollback; its worst case is about 45 s (`RuntimeSwitchController.Timing`).
    /// The web client uses the same deadline (`RPC_TIMEOUTS_MS`).
    static let clientTimeoutSeconds = 90

    @Option(name: .long, help: "Session UUID") var session: String
    @Argument(help: "Target runtime: terminal or sdk") var runtime: String
    @Flag(name: .long, help: "Switch even mid-turn: an SDK turn is interrupted, a terminal agent is closed")
    var force: Bool = false

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        guard ["terminal", "sdk"].contains(runtime) else {
            throw ValidationError("runtime must be terminal or sdk (got '\(runtime)')")
        }
    }

    public func run() throws {
        var params: [String: JSONValue] = [
            "session_id": .string(session),
            "runtime": .string(runtime),
        ]
        if force { params["force"] = .bool(true) }
        let result = try rpc("set-runtime", params: params, timeoutSeconds: Self.clientTimeoutSeconds)
        printJSON(result)
    }
}
