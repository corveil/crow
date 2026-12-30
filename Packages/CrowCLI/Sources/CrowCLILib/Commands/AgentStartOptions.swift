import ArgumentParser
import CrowIPC
import Foundation

/// The agent a new session runs, and how (crow#1988): the flags `start-work`,
/// `work-on-issue`, `start-review`, `spawn-child` and `new-session` share, and
/// what New's options control sends. crowd checks them against the session.
struct AgentStartOptions: ParsableArguments {
    static let note = """
    --agent, --model, --effort and --permission-mode pick how the session's \
    agent runs; `crow start-options` lists what each agent takes. A model, an \
    effort or a mode needs the SDK runtime: a session that would run in a \
    terminal refuses them, and nothing is created.
    """

    @Option(name: .long, help: "Agent kind (e.g. claude-code, codex); the configured one when omitted")
    var agent: String?
    @OptionGroup var tuning: AgentTuningOptions

    init() {}

    func check() throws {
        if let agent, agent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--agent must not be blank (e.g. claude-code, codex).")
        }
        try tuning.check()
    }

    func add(to params: inout [String: JSONValue]) {
        if let agent { params["agent_kind"] = .string(agent.trimmingCharacters(in: .whitespacesAndNewlines)) }
        tuning.add(to: &params)
    }
}

/// The three an SDK session takes, for a verb whose `--agent` is its own.
struct AgentTuningOptions: ParsableArguments {
    @Option(name: .long, help: "The SDK session's model") var model: String?
    @Option(name: .long, help: "The SDK session's effort level") var effort: String?
    @Option(name: .customLong("permission-mode"), help: ArgumentHelp(
        "The SDK session's permission mode", valueName: "plan|default|acceptEdits|auto"))
    var permissionMode: String?

    static let modes = ["plan", "default", "acceptEdits", "auto"]

    init() {}

    func check() throws {
        for (flag, value) in [("--model", model), ("--effort", effort)] {
            if let value, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ValidationError("\(flag) must not be blank.")
            }
        }
        if let permissionMode, !Self.modes.contains(permissionMode) {
            throw ValidationError("--permission-mode must be one of: \(Self.modes.joined(separator: ", ")).")
        }
    }

    func add(to params: inout [String: JSONValue]) {
        if let model { params["model"] = .string(model) }
        if let effort { params["effort"] = .string(effort) }
        if let permissionMode { params["permission_mode"] = .string(permissionMode) }
    }
}

/// `crow start-preview` (crow#1988): what a link is and what New would do with
/// it. Reads only.
public struct StartPreviewCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "start-preview",
        abstract: "Say what an issue or pull request link would start",
        discussion: """
        Reads the link and creates nothing. kind is issue, pull_request or \
        unsupported; repo, number, title, author and state come from the \
        tracker; workspace is where the session would be set up, and \
        clones_repo whether the repo would be cloned there first; mine says \
        whether a pull request is yours, and self_review whether its workspace \
        reviews your own; session is the live session that already has the \
        link; problem says why it can't be started, or what couldn't be read.
        """)

    @Option(name: .long, help: "An issue or pull request URL, or a Jira key") var url: String

    public init() {}

    public func validate() throws {
        if url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--url must not be blank.")
        }
    }

    public func run() throws {
        printJSON(try rpc("start-preview", params: ["url": .string(url)], timeoutSeconds: 60))
    }
}

/// `crow start-options` (crow#1988): the agents New offers.
public struct StartOptionsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "start-options",
        abstract: "List the agents a session can start with, and their models, efforts and modes",
        discussion: """
        One row per agent New offers (Claude Code, Codex, OpenCode, Grok Build and Antigravity): whether it is \
        installed (available), the runtime a work session, a Manager and a \
        review would get, sdk_problem when this host can't start it on the SDK \
        runtime, and its models, effort_levels and permission_modes. The models \
        are the ones a running session last reported. manager_permission_modes and \
        manager_permission_mode are the modes a Manager on that agent takes and the \
        one it starts in: OpenCode's have auto only while the operator lets its \
        Managers run without asking, Grok Build has only plan and default, and Antigravity has no auto. defaults names the agent \
        and mode each kind of session starts with.
        """)

    public init() {}

    public func run() throws {
        // The first call may wait for crowd's check of the Codex, OpenCode, Grok and Antigravity binaries.
        printJSON(try rpc("start-options", timeoutSeconds: 60))
    }
}
