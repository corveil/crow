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
//
// Picking the machine (crow#1832), behind the machines.picker trial flag:
// `crow machines list` shows each machine's score inputs and score, `crow
// machines weight` sets this crowd's weight for one, and `crow machines picks`
// sums the pick log.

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
        abstract: "Your machines: those registered in Corveil, how the machine picker weighs them, the Crows on your tailnet, and each one's build",
        subcommands: [
            MachinesList.self, MachinesWeight.self, MachinesPicks.self, MachinesPeers.self, MachinesBuilds.self,
        ]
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

        With the machines.picker trial on, each machine also has its score \
        inputs (cores, cpu, free_memory, sampled_at, weight, always_on) and \
        its score, or skip with the reason the picker passes it over \
        (offline, busy, low_memory, stale_sample, manual_only, \
        dispatch_unconfirmed, …), pickable (whether you can still pick it \
        by hand) and dispatch_confirmed. Automatic never picks a machine \
        whose dispatch opt-in Corveil doesn't report (dispatch_confirmed \
        false); you still can. This \
        machine is listed from its own sample, even when no gateway answers. \
        --workspace asks only that workspace's gateway, scores each machine \
        for a session there (--agent and --mode narrow it), and adds auto: \
        the machine Automatic would pick now, or auto_error when none fits, \
        and best_unconfirmed when it passed over a better machine whose \
        opt-in is unknown. --mode work, explore or review scores this \
        machine as crow dispatch does, through its own opt-in, so auto is \
        what crow dispatch --host auto picks; auto_routing corveil means it \
        would leave the run to Corveil's routing.

        --sessions adds to each machine the live sessions Corveil has for it: \
        {id, name, kind, status, agent_kind, activity, activity_since, \
        stuck_reasons, repo, workspace, ticket_url, pr_url, last_seen_at, \
        stale}. They are read only while machines.fleet and machines.identity \
        are on here (sessions_flag says so), and a machine sends its own only \
        with both on there, for workspaces that upload session logs. So an \
        empty list means none was reported, not that none runs. sessions is \
        null, and sessions_errors says why, when a gateway couldn't say. It \
        doesn't go with --workspace.
        """
    )

    @Flag(name: .customLong("sessions"), help: "Add each machine's live sessions, as Corveil has them (machines.fleet)")
    var sessions = false

    @Option(name: .customLong("workspace"), help: "Score for a session in this workspace (machines.picker)")
    var workspace: String?

    @Option(name: .customLong("agent"), help: "Score for a session with this agent kind (machines.picker)")
    var agent: String?

    @Option(name: .customLong("mode"), help: "work, explore, review or manager (machines.picker)")
    var mode: String?

    public init() {}

    public func validate() throws {
        if let mode, MachineDispatchMode(rawValue: mode.lowercased()) == nil {
            throw ValidationError("--mode must be work, explore, review or manager.")
        }
        if sessions, workspace != nil { throw ValidationError("--sessions doesn't go with --workspace.") }
    }

    func params() -> [String: JSONValue] {
        var p: [String: JSONValue] = [:]
        if sessions { p["sessions"] = .bool(true) }
        if let workspace { p["workspace"] = .string(workspace) }
        if let agent { p["agent"] = .string(agent) }
        if let mode { p["mode"] = .string(mode.lowercased()) }
        return p
    }

    public func run() throws { printJSON(try rpc("machines-list", params: params(), timeoutSeconds: 60)) }
}

public struct MachinesWeight: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "weight",
        abstract: "Set how much this machine's picker likes sending work to a machine",
        discussion: """
        prefer (100), normal (50, a machine with none set), less (25) or \
        manual (0: Automatic never picks it, but you still can). The \
        picker's score is weight × cores × (1 − CPU) × free memory. A run \
        crow dispatch --host auto leaves to Corveil's routing (when the best \
        machine's opt-in is unknown) isn't scored: the first opted-in \
        machine to poll takes it, whatever its weight or load. The \
        weights are this crowd's own, kept in machine.json, so each of your \
        machines weighs the others its own way. <machine> is a machine id, a \
        label (looked up among your registered machines) or this. Prints \
        {machine_uid, label, weight, weight_value, weights}.
        """
    )

    @Argument(help: "A machine id or label, or this")
    var machine: String

    @Argument(help: "prefer, normal, less or manual")
    var weight: String

    public init() {}

    public func validate() throws {
        guard MachineWeight(argument: weight) != nil else {
            throw ValidationError("weight must be prefer, normal, less or manual.")
        }
    }

    func params() -> [String: JSONValue] {
        ["machine": .string(machine), "weight": .string(MachineWeight(argument: weight)?.rawValue ?? weight)]
    }

    public func run() throws { printJSON(try rpc("machines-weight-set", params: params(), timeoutSeconds: 60)) }
}

public struct MachinesPicks: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "picks",
        abstract: "Sum the machine picks of the last few days: each machine's share",
        discussion: """
        Reads {devRoot}/.claude/machine-picks.jsonl, where crowd logs every \
        pick (crow create-manager --host and spawn-child --host, New's Host, \
        crow dispatch with machines.picker on): when, manual or automatic, \
        the machine chosen and every candidate's score or skip reason. \
        Prints {days, since, total, landed, automatic, manual, no_fit, \
        corveil_routed, failed, others_unasked, machines: \
        [{machine_uid, label, this_machine, picks, automatic, manual, \
        share}], log}. share is each machine's part of the landed picks; \
        no_fit counts picks no machine could take, and failed those whose \
        start or send failed; corveil_routed counts crow dispatch --host \
        auto runs left to Corveil's routing; others_unasked counts picks \
        made among this machine alone because the workspace's gateway \
        couldn't be asked. A Manager started without a host isn't a pick.
        """
    )

    @Option(name: .customLong("days"), help: "How many days back (1–365, default 7)")
    var days: Int = 7

    public init() {}

    public func validate() throws {
        guard (1...365).contains(days) else { throw ValidationError("--days must be 1–365.") }
    }

    public func run() throws { printJSON(try rpc("machines-picks-get", params: ["days": .int(days)])) }
}

public struct MachinesPeers: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "peers",
        abstract: "List your other Crows, found on your tailnet",
        discussion: """
        While the machines.tailnet trial flag is on, crowd reads tailscale \
        status once a minute and asks each of your online Macs and Linux \
        machines whether it runs Crow, at https://<its tailnet name>. Only a \
        Crow with the flag on too, behind tailscale serve on port 443, says \
        so. Nothing secret is sent. Needs no Corveil.

        Prints {version, flag, tailscale: {state, error, checked_at}, \
        this_machine, peers, others}. Each peer has machine_id, label, \
        build, protocol, web_url, node, node_id, os, owner, online, reachable, path \
        (direct or relayed, null while idle), last_seen_at, last_ok_at and \
        last_error. A machine that went away stays listed with reachable \
        false until crowd restarts. others are your machines that aren't in \
        peers, with the reason: offline, not_asked, no_answer, not_crow, \
        this_machine_id or duplicate_machine_id. this_machine.web_url is \
        this Crow's own tailnet address, and hint says what keeps the \
        others from finding it. With the flag off, nothing is asked and the \
        lists are empty.
        """
    )

    @Flag(name: .customLong("refresh"), help: "Ask every machine now, instead of printing the last answers")
    var refresh = false

    public init() {}

    func params() -> [String: JSONValue] { refresh ? ["refresh": .bool(true)] : [:] }

    public func run() throws { printJSON(try rpc("machines-peers-get", params: params(), timeoutSeconds: 60)) }
}

public struct MachinesBuilds: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "builds",
        abstract: "Show which Crow build each of your machines runs, and how far behind main it is",
        discussion: """
        Joins this machine, the Crows found on your tailnet (machines.tailnet) \
        and the machines registered in Corveil. Prints {version, machines, \
        unknown, errors, checked_at}. Each machine has machine_id, label, \
        this_machine, online, last_seen_at, sources (this, tailscale, corveil), \
        version, sha, commit_date, state (up_to_date, behind or unknown), \
        behind_by, stale, compare_url and reason. stale is true for a build \
        that is behind and more than a week old; the web UI then says so at the \
        top. unknown lists the machines on your tailnet whose build can't be \
        read, with the reason crow machines peers gives: not_crow is also what \
        a Crow too old to answer looks like. A source that can't be read is in \
        errors and hides nothing else.

        crowd looks once an hour while the version check is on, and keeps an \
        answer for five minutes. --refresh asks every machine, Corveil and \
        GitHub now.
        """
    )

    @Flag(name: .customLong("refresh"), help: "Ask everything again, instead of printing the last answers")
    var refresh = false

    public init() {}

    func params() -> [String: JSONValue] { refresh ? ["refresh": .bool(true)] : [:] }

    public func run() throws { printJSON(try rpc("machines-builds-get", params: params(), timeoutSeconds: 120)) }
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
        prints the session id. With the machines.picker trial on, auto runs \
        the picker (crow machines list --workspace --mode work shows the \
        scores): the run is pinned to the best machine that can take it and \
        has confirmed it takes dispatch (this one only if its own dispatch \
        policy would take the run as sent). When the best one is a machine \
        whose opt-in Corveil doesn't report, or such a machine sends no load \
        sample and so might be the best, the run isn't pinned: it is left to \
        Corveil's routing, as with the trial off (routing: corveil, \
        best_unconfirmed and a warning name the machine passed over). When \
        none fits, the error says why each was skipped and nothing is sent. \
        --url takes an issue (work, explore) or a pull request (review); \
        --prompt starts a Manager, or with --repo a ticketless work session on \
        that repo (the receiving machine needs the SDK runtime on for work \
        sessions). --mode defaults from the URL. --autonomy (ship, ask \
        or hold) is for work sessions; a setting the machine couldn't put in \
        force comes back as output.autonomy_error, and a session whose agent \
        didn't start or a Manager that didn't get its prompt as \
        output.start_warning, both printed as a warning. The run goes only \
        through --workspace's own Corveil gateway, so the workspace must be \
        configured here. The receiving machine checks the run against its own \
        allowlist (crow machine dispatch enable). Local-only.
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

    @Option(name: .customLong("autonomy"), help: "The merge setting of a work session: ship, ask or hold")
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
                throw ValidationError("--autonomy must be ship, ask or hold.")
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
                    Self.add(warning: warning, to: &out)
                }
                printJSON(out)
                if status != "completed" && status != "succeeded" { throw ExitCode(1) }
                return
            }
        }
        var out = queued
        out["final"] = .null
        Self.add(warning: "still waiting after \(waitSeconds) s: crow dispatch-status \(runID)", to: &out)
        printJSON(out)
    }

    /// `warning` after any the send's reply already carries, such as why
    /// the run wasn't pinned to a machine.
    static func add(warning: String, to out: inout [String: JSONValue]) {
        out["warning"] = .string([out["warning"]?.stringValue, warning].compactMap { $0 }.joined(separator: "; "))
    }

    /// What a completed run's output says the sender didn't get: an
    /// autonomy the machine couldn't set, or a session whose agent didn't
    /// start or didn't get its prompt. Nil when neither.
    static func warning(output: [String: JSONValue]?) -> String? {
        var parts: [String] = []
        if let problem = output?["autonomy_error"]?.stringValue {
            parts.append("the session started without the merge setting you asked for: \(problem)")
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
