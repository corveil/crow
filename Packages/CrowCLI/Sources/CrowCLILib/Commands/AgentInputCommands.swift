import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

// MARK: - Answer, approve and interrupt (crow#1623)

/// Answer the question a session's agent waits on.
public struct AnswerQuestion: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "answer-question",
        abstract: "Answer the question a session's agent is waiting on",
        discussion: """
            --answers is a JSON array with one object per question, in the order asked: \
            {"selected": [0], "other": "…"}, where selected holds 0-based option indices \
            and other holds free text instead of (or, for a multi-select question, as well \
            as) an option. For a session on the SDK runtime the answers go to the agent as \
            data ("delivered": "runtime"); for a terminal session Crow picks them in the \
            agent's picker ("delivered": "picker", or "fallback" when it had to send them \
            as a message). Name the question with --tool-id (the AskUserQuestion tool call) \
            or, on an SDK session, --request (pending_request.id in get-session, or any id \
            in agent_runner.pending_requests when several are open); without \
            either it answers the session's one open question, and fails when there is \
            none or more than one. A question that is no longer pending or live is \
            refused: answer it with crow send instead.
            """)
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .customLong("tool-id"), help: "The AskUserQuestion tool call's id")
    var toolID: String?
    @Option(name: .customLong("request"), help: "SDK sessions: the question's request id")
    var requestID: String?
    @Option(name: .long, help: "JSON array, one {\"selected\":[…],\"other\":\"…\"} per question")
    var answers: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        if toolID != nil, requestID != nil {
            throw ValidationError("Give --tool-id or --request, not both.")
        }
        _ = try Self.parseAnswers(answers)
    }

    /// `--answers` as the RPC takes it.
    static func parseAnswers(_ raw: String) throws -> [JSONValue] {
        guard let data = raw.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              let items = value.arrayValue, !items.isEmpty else {
            throw ValidationError(#"--answers must be a JSON array of answers, e.g. '[{"selected":[0]}]'."#)
        }
        for (index, item) in items.enumerated() {
            guard let o = item.objectValue else {
                throw ValidationError("--answers[\(index)] must be an object with selected and/or other.")
            }
            if let unknown = o.keys.first(where: { $0 != "selected" && $0 != "other" }) {
                throw ValidationError("--answers[\(index)] has an unknown key \(unknown): use selected and other.")
            }
            if let selected = o["selected"], selected != .null {
                guard let indices = selected.arrayValue, indices.allSatisfy({ ($0.intValue ?? -1) >= 0 }) else {
                    throw ValidationError("--answers[\(index)].selected must be an array of 0-based option indices.")
                }
            }
            if let other = o["other"], other != .null, other.stringValue == nil {
                throw ValidationError("--answers[\(index)].other must be a string.")
            }
        }
        return items
    }

    var params: [String: JSONValue] {
        var params: [String: JSONValue] = [
            "session_id": .string(session),
            "answers": .array((try? Self.parseAnswers(answers)) ?? []),
        ]
        if let toolID { params["tool_id"] = .string(toolID) }
        if let requestID { params["request_id"] = .string(requestID) }
        return params
    }

    public func run() throws {
        printJSON(try rpc("answer-question", params: params))
    }
}

/// Answer an approval an SDK session's agent waits on.
public struct Approve: ParsableCommand {
    /// The decisions, as the CLI spells them. `accept-for-session` is the
    /// older spelling of `always`, kept so scripts that use it still work.
    static let decisions = ["accept", "always", "decline", "cancel"]
    static let aliases = ["accept-for-session": "always"]

    public static let configuration = CommandConfiguration(
        commandName: "approve",
        abstract: "Answer an approval an SDK session's agent is waiting on",
        discussion: """
            For a session on the SDK runtime. --decision accept lets this one tool call run; \
            always also allows calls like it for the rest of the session ("Always allow \
            this session", only where the request offers it; accept-for-session is the same \
            decision); decline refuses it and the turn goes on, with --feedback telling the \
            agent what to do instead; cancel refuses it and stops the turn. --request names \
            it (pending_request.id in get-session, or any id in \
            agent_runner.pending_requests); without it, it answers the session's one open \
            approval, and fails when there is none or several (listing their ids). \
            An MCP server's form is filled in with --answer <question id>=<answer> and \
            --decision accept: a choice by its label, anything else as typed, and the \
            flag again for another field or another choice of a multi-select one; a \
            field left out gets its default, and <question id>= sends it empty. \
            get-session lists a pending form's fields as pending_request.questions \
            (id, question, options, default, required) beside its reason. \
            Refused for terminal sessions and for a \
            request that is no longer pending or live. Prints {session_id, request_id, decision}.
            """)
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .customLong("request"), help: "The approval's request id (pending_request.id in get-session)")
    var requestID: String?
    @Option(name: .long, help: "accept, always, decline or cancel")
    var decision: String
    @Option(name: [.customLong("feedback"), .customLong("message")],
            help: "With --decision decline: what the agent should do instead (--message is the same)")
    var feedback: String?
    @Option(name: .customLong("answer"),
            help: "With --decision accept: <question id>=<answer> for an MCP server's form (ids in get-session's pending_request.questions), or <question id>= to send it empty; repeat it for more")
    var answers: [String] = []

    public init() {}

    /// The decision as the CLI documents it: `accept-for-session` reads `always`.
    var canonicalDecision: String { Self.aliases[decision] ?? decision }

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        guard Self.decisions.contains(canonicalDecision) else {
            throw ValidationError("--decision must be one of: \(Self.decisions.joined(separator: ", ")).")
        }
        if feedback != nil, canonicalDecision != "decline" {
            throw ValidationError("--feedback goes only with --decision decline.")
        }
        if !answers.isEmpty, canonicalDecision != "accept" {
            throw ValidationError("--answer goes only with --decision accept: it fills in the form it approves.")
        }
        for answer in answers where Self.splitAnswer(answer) == nil {
            throw ValidationError("--answer takes <question id>=<answer> (got \(answer)).")
        }
    }

    /// `id=answer` as its question id and answer, or nil without an id or `=`.
    static func splitAnswer(_ raw: String) -> (id: String, answer: String)? {
        guard let eq = raw.firstIndex(of: "=") else { return nil }
        let id = raw[..<eq].trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty else { return nil }
        return (id, String(raw[raw.index(after: eq)...]))
    }

    var params: [String: JSONValue] {
        var params: [String: JSONValue] = [
            "session_id": .string(session),
            "decision": .string(canonicalDecision),
        ]
        if let requestID { params["request_id"] = .string(requestID) }
        if let feedback { params["message"] = .string(feedback) }
        // Each question's answers in the order given: a multi-select's choices.
        var byID: [String: [JSONValue]] = [:]
        for case let (id, answer)? in answers.map(Self.splitAnswer) { byID[id, default: []].append(.string(answer)) }
        if !byID.isEmpty { params["answers"] = .object(byID.mapValues { .array($0) }) }
        return params
    }

    public func run() throws {
        printJSON(try rpc("approve", params: params))
    }
}

/// Stop an SDK session's running turn.
public struct Interrupt: ParsableCommand {
    /// How long the CLI waits for the turn to end.
    static let stopTimeout: TimeInterval = 20

    public static let configuration = CommandConfiguration(
        commandName: "interrupt",
        abstract: "Stop an SDK session's running turn",
        discussion: """
            For a session on the SDK runtime. Asks the agent to stop its turn, then waits \
            (polling get-session) up to 20 seconds for it to stop working, and prints \
            "stopped". If it still runs, it says so and exits non-zero: use --force, which \
            kills the agent's process group at once (the runner stays, and the next \
            message starts it again). Interrupting a session with no turn running does \
            nothing and exits 0. --force kills the agent whenever a runner is attached, \
            turn or no turn: it is the way out when the agent is stuck whatever state it \
            reports. --with-children also stops the running turn of each of the session's \
            live children, the sessions crow spawn-child started from it, and lists them \
            under children; it waits for the session itself only. Without it, only the \
            session stops.
            """)
    @Option(name: .long, help: "Session UUID") var session: String
    @Flag(name: .long, help: "Kill the agent's process group now instead of asking it to stop")
    var force: Bool = false
    @Flag(name: .customLong("with-children"), help: "Also stop the running turns of the session's live children")
    var withChildren: Bool = false

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    var params: [String: JSONValue] {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if force { params["force"] = .bool(true) }
        if withChildren { params["with_children"] = .bool(true) }
        return params
    }

    public func run() throws {
        var result = try rpc("interrupt", params: params)
        guard result["outcome"]?.stringValue == "interrupt_requested" else {
            printJSON(result)
            return
        }
        let (stopped, last) = try Self.waitUntilStopped(
            timeout: Self.stopTimeout, fetch: { try AgentWait.fetch(session: session) })
        result["stopped"] = .bool(stopped)
        result["agent_state"] = last.agentState.map { .string($0) } ?? .null
        result["turn_state"] = last.turnState.map { .string($0) } ?? .null
        printJSON(result)
        if !stopped {
            warn("the agent did not stop within \(AgentWait.formatSeconds(Self.stopTimeout))s. "
                 + "Use crow interrupt --session \(session) --force to kill it.")
            throw ExitCode.failure
        }
    }

    /// Poll until the session's agent is no longer working, or `timeout`
    /// passes. Returns whether it stopped, and the last snapshot read.
    static func waitUntilStopped(
        timeout: TimeInterval,
        interval: TimeInterval = AgentWait.pollInterval,
        now: () -> Date = Date.init,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        fetch: () throws -> AgentWait.Snapshot
    ) throws -> (stopped: Bool, last: AgentWait.Snapshot) {
        let deadline = now().addingTimeInterval(timeout)
        while true {
            let snap = try fetch()
            if !snap.isWorking { return (true, snap) }
            if now() >= deadline { return (false, snap) }
            sleep(max(0, min(interval, deadline.timeIntervalSince(now()))))
        }
    }
}

/// Stop one task of an SDK session, or all of them, while the session goes on (crow#1697).
public struct StopAgentTask: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "stop-agent-task",
        abstract: "Stop one background task of an SDK session (a command, Monitor or subagent), or all of them",
        discussion: """
            For a session on the SDK runtime. Stops the task named by --task (its task_id: \
            the task.updated events in crow agent-events name it), or with --all every \
            running task that isn't housekeeping, without stopping the session: the turn, \
            if one runs, and the agent go on. Claude Code stops background commands, \
            Monitors and subagents alike; stopping a subagent stops the commands it runs. \
            Waits for each task to end, about 5 seconds at most, and prints {task_id, \
            stopped, status} for one task, or {all, stopped, tasks: [...]} for all of them. \
            A task that wasn't stopped carries a reason: not_running (it ended on its own \
            first; status says how), timeout (it hadn't ended in time; the stop may still \
            land), unsupported, failed or unknown_task. A --task that isn't running is \
            refused. Exits non-zero when a task may still be running.
            """)
    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .customLong("task"), help: "The task's task_id") var taskID: String?
    @Flag(name: .long, help: "Stop every running task that isn't housekeeping") var all: Bool = false

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        let named = !(taskID ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        if named && all {
            throw ValidationError("Give --task <task_id> or --all, not both.")
        }
        guard named || all else {
            throw ValidationError("Give --task <task_id> to stop one task, or --all to stop every running task.")
        }
    }

    /// How long the CLI waits for crowd's answer. The runner answers within
    /// about 5 s, but crowd holds a stop behind a runner start in flight:
    /// up to 8 s for the old runner to exit, 15 s to connect and 30 s for
    /// `start` (130 s for Grok Build's, crow#2042), then the stop's own 30 s command wait (`AgentRuntimeSupervisor`'s
    /// `Timing`). The default 30 s read could give up while crowd would
    /// still answer; a retry with the same command id is safe either way.
    /// The web client's table matches.
    static let rpcTimeout = 190

    var params: [String: JSONValue] {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if all {
            params["all"] = .bool(true)
        } else if let taskID {
            params["task_id"] = .string(taskID.trimmingCharacters(in: .whitespaces))
        }
        return params
    }

    public func run() throws {
        let result = try rpc("stop-agent-task", params: params, timeoutSeconds: Self.rpcTimeout)
        printJSON(result)
        let running = Self.mayStillRun(result)
        guard running.isEmpty else {
            for line in running { warn(line) }
            throw ExitCode.failure
        }
    }

    /// The tasks of a `stop-agent-task` answer that may still run: not
    /// stopped, and not found already ended. One line each, for the warning.
    static func mayStillRun(_ result: [String: JSONValue]) -> [String] {
        let outcomes = result["tasks"]?.arrayValue?.compactMap(\.objectValue) ?? [result]
        return outcomes.compactMap { o in
            guard o["stopped"]?.boolValue != true, o["reason"]?.stringValue != "not_running" else { return nil }
            let id = o["task_id"]?.stringValue ?? "?"
            let reason = o["reason"]?.stringValue ?? "no reason given"
            return "task \(id) wasn't stopped (\(reason)" + (o["error"]?.stringValue.map { ": \($0)" } ?? "") + ")."
        }
    }
}
