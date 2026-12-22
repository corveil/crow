import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

// Sending a session to another of your machines (crow#1824), behind the
// machines.dispatch trial flag.
//
// - `crow machine dispatch enable|disable|show|approve|decline`: this
//   machine's opt-in (local-only) and the runs waiting for approval.
// - `crow machines list`: your machines registered in Corveil.
// - `crow dispatch`: queue a session for one of them (local-only).
// - `crow dispatch-status`: a queued run's state.

/// A comma-separated list flag's values, trimmed, blanks dropped.
func commaList(_ raw: String?) -> [String]? {
    raw.map { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
}

// MARK: - crow machine dispatch

public struct MachineDispatch: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "dispatch",
        abstract: "Whether this machine takes sessions sent from your other machines through Corveil",
        discussion: """
        Off by default. While the machines.dispatch and machines.identity \
        trial flags are on and this machine is opted in, crowd polls each \
        Corveil destination every 15 s for sessions queued for it (crow \
        dispatch on another machine, or a Corveil decision). A run must name \
        an allowlisted workspace and kind, come from the person this machine \
        is registered to, open a URL in a repository the workspace tracks, and \
        fit the hourly budget and the concurrency cap. A run that didn't come \
        from your own crow dispatch waits in the Inbox for Approve or Decline. \
        The opt-in is kept in machine.json beside the machine id, so it never \
        travels with a copied config.json.
        """,
        subcommands: [
            MachineDispatchShow.self, MachineDispatchEnable.self, MachineDispatchDisable.self,
            MachineDispatchApprove.self, MachineDispatchDecline.self,
        ]
    )

    public init() {}
}

public struct MachineDispatchShow: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show the opt-in, the poller's state, runs waiting for approval and recent runs",
        discussion: """
        Prints {machine_id, label, flag, identity_flag_on, enabled, settings, \
        active, idle_reason, destinations, pending_approvals, in_flight, \
        recent}. idle_reason says why nothing is polled (a flag off, or \
        dispatch not enabled). Each recent run has its state: starting, \
        started, completed, failed, refused or declined.
        """
    )

    public init() {}

    public func run() throws { printJSON(try rpc("machine-dispatch-get")) }
}

public struct MachineDispatchEnable: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "enable",
        abstract: "Let this machine take dispatched sessions for some workspaces and kinds",
        discussion: """
        --workspaces and --kinds are allowlists: a run for anything else is \
        refused. --kinds takes work, explore, review and manager. --agents \
        limits which agent a run may name (default: any installed here). A \
        flag left out keeps its current value. Local-only.
        """
    )

    @Option(name: .customLong("workspaces"), help: "Comma-separated workspace names")
    var workspaces: String?

    @Option(name: .customLong("kinds"), help: "Comma-separated kinds: work, explore, review, manager")
    var kinds: String?

    @Option(name: .customLong("agents"), help: "Comma-separated agent kinds a run may name")
    var agents: String?

    @Option(name: .customLong("max-concurrent"), help: "Dispatched sessions starting at once (1–10, default 2)")
    var maxConcurrent: Int?

    @Option(name: .customLong("per-hour"), help: "Dispatched sessions started in any hour (1–60, default 6)")
    var perHour: Int?

    @Flag(name: .customLong("require-approval"), inversion: .prefixedNo,
          help: "Ask in the Inbox before every run, even your own")
    var requireApproval: Bool?

    public init() {}

    func params() -> [String: JSONValue] {
        var p: [String: JSONValue] = ["enabled": .bool(true)]
        if let list = commaList(workspaces) { p["workspaces"] = .array(list.map { .string($0) }) }
        if let list = commaList(kinds) { p["kinds"] = .array(list.map { .string($0) }) }
        if let list = commaList(agents) { p["agents"] = .array(list.map { .string($0) }) }
        if let maxConcurrent { p["max_concurrent"] = .int(maxConcurrent) }
        if let perHour { p["per_hour"] = .int(perHour) }
        if let requireApproval { p["require_approval"] = .bool(requireApproval) }
        return p
    }

    public func run() throws { printJSON(try rpc("machine-dispatch-set", params: params())) }
}

public struct MachineDispatchDisable: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "disable",
        abstract: "Stop taking dispatched sessions (the allowlists are kept for the next enable)",
        discussion: "Local-only. Runs already starting finish."
    )

    public init() {}

    public func run() throws { printJSON(try rpc("machine-dispatch-set", params: ["enabled": .bool(false)])) }
}

public struct MachineDispatchApprove: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "approve",
        abstract: "Approve a dispatched run waiting in the Inbox: claim it and start its session"
    )

    @Argument(help: "The run id (crow machine dispatch show lists them)")
    var runID: String

    public init() {}

    public func run() throws {
        printJSON(try rpc("machine-dispatch-approve", params: ["run_id": .string(runID)], timeoutSeconds: 60))
    }
}

public struct MachineDispatchDecline: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "decline",
        abstract: "Decline a dispatched run waiting in the Inbox: it fails with \"declined by the operator\""
    )

    @Argument(help: "The run id (crow machine dispatch show lists them)")
    var runID: String

    public init() {}

    public func run() throws {
        printJSON(try rpc("machine-dispatch-decline", params: ["run_id": .string(runID)], timeoutSeconds: 60))
    }
}

// MARK: - crow machines

public struct Machines: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "machines",
        abstract: "Your machines registered in Corveil",
        subcommands: [MachinesList.self]
    )

    public init() {}
}

public struct MachinesList: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List your registered machines: online, workspaces, agents and whether each takes dispatch",
        discussion: """
        Prints {machines, errors}. Each machine has id, machine_uid, label, \
        os, arch, crow_version, always_on, online, last_seen_at, workspaces, \
        agent_kinds, dispatch (null when Corveil doesn't report it), \
        this_machine and base_url. Asks each Corveil destination of the \
        workspaces that upload session logs; one that fails is listed in \
        errors.
        """
    )

    public init() {}

    public func run() throws { printJSON(try rpc("machines-list", timeoutSeconds: 60)) }
}

// MARK: - crow dispatch

public struct DispatchSend: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "dispatch",
        abstract: "Send a session to another of your machines through Corveil",
        discussion: """
        Queues a crow-session run in Corveil for the machine --host names (its \
        machine id or label, or auto for any of your machines that has the \
        workspace and is online), then waits for that machine to start it and \
        prints the session id. --url takes an issue (work, explore) or a pull \
        request (review); --prompt starts a Manager, or with --repo a \
        ticketless work session on that repo (the receiving machine needs the \
        threads.children trial on). --mode defaults from the URL. --autonomy \
        (full-send or full-stop) is for work sessions; a mode the machine \
        couldn't put in force comes back as output.autonomy_error, and a \
        session whose agent didn't start or a Manager that didn't get its \
        prompt as output.start_warning, both printed as a warning. The run \
        goes only through --workspace's own Corveil gateway, so the workspace \
        must be configured here. The receiving machine checks the run against \
        its own allowlist (crow machine dispatch enable). Local-only.
        """
    )

    @Option(name: .customLong("host"), help: "Machine id or label, or auto")
    var host: String = "auto"

    @Option(name: .customLong("workspace"), help: "The workspace the session runs in")
    var workspace: String

    @Option(name: .customLong("url"), help: "An issue or pull request URL")
    var url: String?

    @Option(name: .customLong("prompt"), help: "A Manager's first message")
    var prompt: String?

    @Option(name: .customLong("repo"), help: "The repository a prompt is for (owner/repo)")
    var repo: String?

    @Option(name: .customLong("mode"), help: "work, explore, review or manager")
    var mode: String?

    @Option(name: .customLong("agent"), help: "The agent kind (manager runs only)")
    var agent: String?

    @Option(name: .customLong("autonomy"), help: "full-send or full-stop for a work session")
    var autonomy: String?

    @Option(name: .customLong("expires-in"), help: "How long the run may wait: seconds or a duration (24h)")
    var expiresIn: String?

    @Flag(name: .customLong("no-wait"), help: "Print the queued run and return without waiting")
    var noWait = false

    @Option(name: .customLong("wait-seconds"), help: "How long to wait for the session (default 900)")
    var waitSeconds: Int = 900

    public init() {}

    public func validate() throws {
        if (url == nil) == (prompt == nil) {
            throw ValidationError("Give exactly one of --url or --prompt.")
        }
        if let mode, !["work", "explore", "review", "manager"].contains(mode.lowercased()) {
            throw ValidationError("--mode must be work, explore, review or manager.")
        }
        if repo != nil, prompt == nil {
            throw ValidationError("--repo goes with --prompt: a ticketless work session on that repo.")
        }
        if let autonomy {
            guard SessionAutonomy(argument: autonomy) != nil else {
                throw ValidationError("--autonomy must be full-send or full-stop.")
            }
            let effective = mode?.lowercased()
                ?? (url.map { $0.contains("/pull/") ? "review" : "work" } ?? (repo != nil ? "work" : "manager"))
            guard effective == "work" || effective == "explore" else {
                throw ValidationError("--autonomy applies to work sessions only.")
            }
        }
    }

    func params() -> [String: JSONValue] {
        var p: [String: JSONValue] = ["workspace": .string(workspace), "host": .string(host)]
        let optional: [(String, String?)] = [
            ("url", url), ("prompt", prompt), ("repo", repo), ("mode", mode?.lowercased()), ("agent", agent),
            ("autonomy", autonomy), ("expires_in", expiresIn),
        ]
        for (key, value) in optional { if let value { p[key] = .string(value) } }
        return p
    }

    public func run() throws {
        let queued = try rpc("dispatch-send", params: params(), timeoutSeconds: 60)
        guard !noWait, let runID = queued["run_id"]?.stringValue else {
            printJSON(queued)
            return
        }
        FileHandle.standardError.write(Data("queued run \(runID); waiting for the machine to start it\n".utf8))
        // Asked of the gateway the run was queued on only: another
        // gateway's locked key or silence can't hold the answer up.
        var getParams: [String: JSONValue] = ["run_id": .string(runID)]
        if let baseURL = queued["base_url"]?.stringValue { getParams["base_url"] = .string(baseURL) }
        let deadline = Date().addingTimeInterval(TimeInterval(waitSeconds))
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 5)
            guard let state = try? rpc("dispatch-get", params: getParams, timeoutSeconds: 30)
            else { continue }
            let status = state["status"]?.stringValue ?? ""
            if ["completed", "succeeded", "failed", "expired", "cancelled"].contains(status) {
                var out = queued
                out["final"] = .object(state)
                if let warning = Self.warning(output: state["output"]?.objectValue) {
                    out["warning"] = .string(warning)
                }
                printJSON(out)
                if status != "completed" && status != "succeeded" { throw ExitCode(1) }
                return
            }
        }
        var out = queued
        out["final"] = .null
        out["warning"] = .string("still waiting after \(waitSeconds) s: crow dispatch-status \(runID)")
        printJSON(out)
    }

    /// What a completed run's output says the sender didn't get: an
    /// autonomy the machine couldn't set, or a session whose agent didn't
    /// start or didn't get its prompt. Nil when neither.
    static func warning(output: [String: JSONValue]?) -> String? {
        var parts: [String] = []
        if let problem = output?["autonomy_error"]?.stringValue {
            parts.append("the session started without the autonomy you asked for: \(problem)")
        }
        if let problem = output?["start_warning"]?.stringValue { parts.append(problem) }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }
}

public struct DispatchStatus: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "dispatch-status",
        abstract: "Show a dispatched run's state, and its session once started",
        discussion: """
        Prints {run_id, status, output, error, worker_id, expires_at, \
        base_url}. output carries session_id, machine_uid and session_name once \
        the machine started it.
        """
    )

    @Argument(help: "The run id crow dispatch printed")
    var runID: String

    public init() {}

    public func run() throws {
        printJSON(try rpc("dispatch-get", params: ["run_id": .string(runID)], timeoutSeconds: 60))
    }
}
