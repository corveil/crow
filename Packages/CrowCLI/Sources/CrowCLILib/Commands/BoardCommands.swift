import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

// Board & workflow verbs (CROW-817) — the CLI half of the actions the web
// Ticket Board / Reviews board expose as buttons. Every method already exists
// on the daemon's command router; these are the `ParsableCommand` wrappers, so
// a Manager agent or a shell script can drive the board without a browser.
//
// None of these are gated in `RPCWebSocketHandler.localOnlyDenial`, and they
// must not be: they are the web board's own RPCs, so gating them to loopback
// would break the board for a remote session.
//
// Every one of them hops onto the daemon's `MainActor` to read `appState`, so
// they queue behind whatever else holds it. On a loaded host that hop alone was
// measured past the 30s `SocketClient` default, which surfaced as a spurious
// "Socket read timed out" on a call the daemon then completed fine — hence the
// explicit 60s floor below, and longer where the handler does real work.
private let boardTimeout = 60

/// The help line the four dispatch verbs share (crow#1804).
private let dispatchNote = """
crowd runs `crow start-work` for each URL, with no LLM and no Manager, and \
answers once the start is under way: "route":"start-work" and a status of \
dispatched or already_dispatching. What came of it goes to the dispatch log \
(`crow dispatch-log`). A setup that fails opens a Manager to finish it.
"""

/// `crow work-on-issue` — crowd sets up a session for the ticket. Same behavior
/// as the board's "Start Working" button and an issue link pasted in New.
public struct WorkOnIssue: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "work-on-issue",
        abstract: "Start a session on a ticket",
        discussion: """
        \(dispatchNote)

        --cascade starts an epic's cascade session, as the board's Cascade \
        does (crow start-work --cascade).

        --wait answers when the setup has finished: status ok with session_id \
        and session_name, or status error with step, message and the \
        fallback_manager finishing it (exit 1). When the ticket is already \
        being set up there is nothing to wait for: status already_dispatching, \
        and exit 1 too.

        \(AgentStartOptions.note)
        """
    )

    @Option(name: .long, help: "Ticket / issue URL") var url: String
    @Flag(name: .long, help: "Wait for the setup to finish and print what it did") var wait = false
    @OptionGroup var cascadeOptions: CascadeOptions
    @OptionGroup var agentOptions: AgentStartOptions

    public init() {}

    public func validate() throws {
        try validateIssueURL(url)
        try cascadeOptions.check()
        try agentOptions.check()
    }

    /// The `work-on-issue` payload, split out so the wire shape is assertable.
    func sentParams() -> [String: JSONValue] {
        var params: [String: JSONValue] = ["url": .string(url)]
        if wait { params["wait"] = .bool(true) }
        cascadeOptions.add(to: &params)
        agentOptions.add(to: &params)
        return params
    }

    public func run() throws {
        // With --wait, as long as `start-work`: a fetch, maybe a clone, a
        // worktree and an agent launch.
        let result = try rpc("work-on-issue", params: sentParams(), timeoutSeconds: wait ? 600 : boardTimeout)
        printJSON(result)
        if Self.failed(result, wait: wait) { throw ExitCode.failure }
    }

    /// With `--wait`, anything but a finished setup is a failure.
    static func failed(_ result: [String: JSONValue], wait: Bool) -> Bool {
        let status = result["status"]?.stringValue
        return wait ? status != "ok" : status == "error"
    }
}

/// `crow batch-work-on-issues` — one start per URL, at most three at once. Same behavior as the board's "Start Working (N)" button.
public struct BatchWorkOnIssues: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "batch-work-on-issues",
        abstract: "Start working on several tickets in one batch",
        discussion: """
        URLs are sent in order: every --url first, then the lines of --urls-file. \
        Malformed URLs are not rejected locally — the daemon drops them into the \
        `rejected` array and starts the rest, so one bad ticket can't block the batch.

        \(dispatchNote) A batch gets one `results` row per URL; at \
        most three run at once.
        """
    )

    @Option(name: .long, parsing: .singleValue, help: "Ticket / issue URL (repeatable)")
    var url: [String] = []
    @Option(name: .customLong("urls-file"),
            help: "Read newline-delimited URLs from a file; '-' reads stdin")
    var urlsFile: String?

    public init() {}

    public func validate() throws {
        guard !url.isEmpty || urlsFile != nil else {
            throw ValidationError("At least one --url or --urls-file is required.")
        }
        // With a file we can't check emptiness until run() reads it; inline-only
        // is checkable now, and blank values would otherwise reach the daemon as
        // rejected entries.
        if urlsFile == nil, try BoardArgs.urlList(url: url, urlsFile: nil).isEmpty {
            throw ValidationError("--url must not be blank.")
        }
    }

    public func run() throws {
        let urls = try BoardArgs.urlList(url: url, urlsFile: urlsFile)
        guard !urls.isEmpty else {
            throw ValidationError("No URLs to send — --urls-file was empty.")
        }
        let result = try rpc("batch-work-on-issues",
                             params: ["urls": .array(urls.map { .string($0) })],
                             timeoutSeconds: boardTimeout)
        printJSON(result)
    }
}

/// `crow explore-issue`: crowd sets up an exploration session. Same worktree/session bootstrap as
/// `work-on-issue`, but seeded with a read/explain-only prompt (CROW-1149).
/// Same behavior as the board's "Start Exploring" action.
public struct ExploreIssue: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "explore-issue",
        abstract: "Start exploring a ticket (read-only)",
        discussion: dispatchNote
    )

    @Option(name: .long, help: "Ticket / issue URL") var url: String

    public init() {}

    public func validate() throws {
        try validateIssueURL(url)
    }

    public func run() throws {
        let result = try rpc("work-on-issue", params: [
            "url": .string(url),
            "explore": .bool(true),
        ], timeoutSeconds: boardTimeout)
        printJSON(result)
    }
}

/// `crow batch-explore-issues` — one exploration per URL.
/// Same behavior as the board's "Start Exploring (N)" action.
public struct BatchExploreIssues: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "batch-explore-issues",
        abstract: "Start exploring several tickets in one batch",
        discussion: """
        URLs are sent in order: every --url first, then the lines of --urls-file. \
        Malformed URLs are not rejected locally — the daemon drops them into the \
        `rejected` array and starts the rest, so one bad ticket can't block the batch.

        \(dispatchNote) A batch gets one `results` row per URL; at \
        most three run at once.
        """
    )

    @Option(name: .long, parsing: .singleValue, help: "Ticket / issue URL (repeatable)")
    var url: [String] = []
    @Option(name: .customLong("urls-file"),
            help: "Read newline-delimited URLs from a file; '-' reads stdin")
    var urlsFile: String?

    public init() {}

    public func validate() throws {
        guard !url.isEmpty || urlsFile != nil else {
            throw ValidationError("At least one --url or --urls-file is required.")
        }
        if urlsFile == nil, try BoardArgs.urlList(url: url, urlsFile: nil).isEmpty {
            throw ValidationError("--url must not be blank.")
        }
    }

    public func run() throws {
        let urls = try BoardArgs.urlList(url: url, urlsFile: urlsFile)
        guard !urls.isEmpty else {
            throw ValidationError("No URLs to send — --urls-file was empty.")
        }
        let result = try rpc("batch-work-on-issues",
                             params: [
                                "urls": .array(urls.map { .string($0) }),
                                "explore": .bool(true),
                             ],
                             timeoutSeconds: boardTimeout)
        printJSON(result)
    }
}

/// `crow start-review` — clones the PR, scaffolds the review skill and spawns a
/// review session. Same behavior as the Reviews board's "Start Review" button.
public struct StartReview: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "start-review",
        abstract: "Start a review session for a pull request",
        discussion: """
        Refuses a pull request the gh account wrote unless a workspace lists its \
        repo as a self-review repo: nothing is cloned, no session is created, and \
        it exits non-zero with the reason.

        --runtime picks where the review agent runs: terminal (a tmux pane) or sdk \
        (Crow's SDK runtime, whose agent loads none of the pull request's own \
        .claude/ config, CLAUDE.md or .mcp.json, nor its .codex/, AGENTS.md or \
        .agents/ skills, which Crow strips; a PR's skills can come back only \
        between gh pr checkout and crow review restrip; nor its opencode.json or \
        .opencode/). An OpenCode review asks you before each command. \
        Without it, the review gets the runtime set for reviews (crow agents set \
        --review-runtime). sdk needs the SDK runtime on (crow agents set \
        --sdk-runtime true) and Claude Code, Codex or OpenCode as the review \
        agent, the last two only where this host can start them on the SDK; otherwise it is refused \
        and nothing is cloned.

        \(AgentStartOptions.note)
        """
    )

    @Option(name: .long, help: "Pull request URL") var url: String

    @Option(name: .long, help: "How the review agent runs: terminal or sdk. Defaults to the runtime set for reviews.")
    var runtime: String?
    @OptionGroup var agentOptions: AgentStartOptions

    public init() {}

    /// The URL with surrounding whitespace removed — what actually goes on the
    /// wire, matching how `BoardArgs.urlList` trims the batch verb's inputs.
    var trimmedURL: String {
        url.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func validate() throws {
        // Only a non-empty check, deliberately: unlike work-on-issue this URL
        // goes to git clone / SessionService rather than terminal keystrokes,
        // so the daemon does not run `isSafeIssueURL` on it either.
        guard !trimmedURL.isEmpty else {
            throw ValidationError("--url must not be blank.")
        }
        if let runtime, !["terminal", "sdk"].contains(runtime) {
            throw ValidationError("runtime must be one of: terminal, sdk")
        }
        try agentOptions.check()
    }

    /// The `start-review` payload. Split out so the wire shape is assertable
    /// without a socket. Run inside a Crow session, it names that session as
    /// `from_session`: the review's parent (crow#1820).
    func sentParams(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: JSONValue] {
        var params: [String: JSONValue] = ["url": .string(trimmedURL)]
        if let runtime { params["runtime"] = .string(runtime) }
        agentOptions.add(to: &params)
        if let caller = callerSession(environment) { params["from_session"] = caller }
        return params
    }

    public func run() throws {
        // Cloning a repo can run well past the default 30s (cf. `crow job run`).
        let result = try rpc("start-review", params: sentParams(), timeoutSeconds: 120)
        printJSON(result)
    }
}

/// `--cascade` and its flags, for `start-work` and `work-on-issue`. crowd
/// checks the flags.
struct CascadeOptions: ParsableArguments {
    @Flag(name: .long, help: "Start the epic's cascade session, which starts a child session per sub-ticket")
    var cascade = false
    @Option(name: .customLong("cascade-flags"), parsing: .unconditional, help: ArgumentHelp(
        "What /crow-cascade-epic takes after the URL, as one argument, e.g. \"--gate auto --wave 2\"",
        valueName: "flags"))
    var cascadeFlags: String?

    init() {}

    func check() throws {
        if cascadeFlags != nil, !cascade { throw ValidationError("--cascade-flags needs --cascade.") }
    }

    func add(to params: inout [String: JSONValue]) {
        guard cascade else { return }
        params["cascade"] = .bool(true)
        if let cascadeFlags { params["cascade_flags"] = .string(cascadeFlags) }
    }
}

/// `crow start-work` — sets up a work session for one ticket URL in `crowd`,
/// with no LLM (crow#1803): what `/crow-workspace <url>` does, run as code.
/// Prints `setup.sh`'s JSON and exits 1 when its `status` is `error`.
public struct StartWork: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "start-work",
        abstract: "Set up a work session for a ticket URL, with no LLM (deterministic /crow-workspace)",
        discussion: """
        Parses the GitHub, GitLab or Jira ticket URL, finds the workspace and \
        clone, fetches the ticket, its default branch and any open PR, renders \
        the skill's prompt, and runs the crow-workspace setup.sh. Names are \
        fixed: {repo}-{number}-{slug}, the slug being the title's first four \
        non-stopwords; an existing PR's branch is used as is. A GitHub repo \
        with no clone here is cloned into the one workspace that claims it, \
        unless a clone's origin has the repo's old name: then that clone is \
        used. --cascade starts an epic's cascade session: it orders the epic's \
        sub-tickets into waves, starts one child session per sub-ticket and \
        opens no PR of its own. --cascade-flags is what /crow-cascade-epic \
        takes after the URL. --explore starts \
        an exploration session. --unattended embeds only comments from the \
        repo's owners, members and collaborators, the ticket's author and you. \
        --runtime terminal|sdk is passed to setup.sh. The output is setup.sh's \
        JSON (status ok with session_id, terminal_id, runtime, worktree_path \
        and branch; or status error with step, message and partial), plus \
        retries, the known errors retried on the way, and cloned_path, the \
        clone it made, if any. Exits 1 on status error.

        \(AgentStartOptions.note)
        """
    )

    @Option(name: .long, help: "Ticket / issue URL (GitHub, GitLab or Jira)") var url: String
    @Flag(name: .long, help: "Start an exploration session (maps the ticket, no edits)") var explore = false
    @OptionGroup var cascadeOptions: CascadeOptions
    @Flag(name: .long, help: "Embed only trusted comments, as a label-started session does") var unattended = false
    @Option(name: .long, help: "How the agent runs: terminal or sdk. Defaults to the configured runtime.")
    var runtime: String?
    @OptionGroup var agentOptions: AgentStartOptions

    public init() {}

    var trimmedURL: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }

    public func validate() throws {
        guard !trimmedURL.isEmpty else { throw ValidationError("--url must not be blank.") }
        if let runtime, !["terminal", "sdk"].contains(runtime) {
            throw ValidationError("runtime must be one of: terminal, sdk")
        }
        if explore, cascadeOptions.cascade {
            throw ValidationError(
                "--explore can't be combined with --cascade; to explore a wave, use --cascade-flags \"--explore\".")
        }
        try cascadeOptions.check()
        try agentOptions.check()
    }

    /// The `start-work` payload, split out so the wire shape is assertable.
    /// Run inside a Crow session, it names that session as `from_session`:
    /// the new session's parent (crow#1820).
    func sentParams(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "url": .string(trimmedURL), "explore": .bool(explore), "unattended": .bool(unattended),
        ]
        if let runtime { params["runtime"] = .string(runtime) }
        cascadeOptions.add(to: &params)
        agentOptions.add(to: &params)
        if let caller = callerSession(environment) { params["from_session"] = caller }
        return params
    }

    public func run() throws {
        // It fetches the ticket, runs setup.sh (git fetch, worktree, session,
        // agent launch) and may retry it: well past the board's 60 s. It may
        // clone the repo first, which alone gets 5 minutes.
        let result = try rpc("start-work", params: sentParams(), timeoutSeconds: 600)
        printJSON(result)
        if result["status"]?.stringValue == "error" { throw ExitCode.failure }
    }
}

/// `crow create-manager` — spawns an additional Manager session, named with the
/// lowest unused "Manager N" (or `--name`). Same behavior as the sidebar's `+`
/// button. `--prompt` / `--prompt-file` seed its first prompt as argv, the way
/// `crow todo explore` does (CROW-1474).
/// Longer than `create-manager`'s own 40 s wait for an SDK Manager's runner
/// to take its prompt (crow#1634).
let createManagerTimeout = 75

/// `create-manager`'s wait with `--host`: a host other than this machine asks
/// the workspace's gateway first, for its key (up to 15 s) and its machines
/// (15 s), before the start's own wait (crow#1832).
func createManagerTimeout(host: String?) -> Int {
    guard let host = host?.trimmingCharacters(in: .whitespaces).lowercased(), !host.isEmpty,
          host != "this", host != "local" else { return createManagerTimeout }
    return createManagerTimeout + 30
}

public struct CreateManager: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "create-manager",
        abstract: "Create an additional Manager session",
        discussion: """
        --workspace tags the new Manager with a workspace for its whole life: it \
        launches with that workspace's AI gateway (and with none when the \
        workspace has none; it never uses the Manager gateway), ships its \
        transcripts when the workspace has session-log upload on, and starts \
        with the workspace's \
        provider, repos and custom instructions. Every extra Manager needs one. \
        Omitted, it comes from the tagged Manager this runs in ($CROW_SESSION_ID), \
        then `defaults.managerWorkspace` (`crow defaults set --manager-workspace`); \
        if neither resolves, the command fails rather than guess. The tag cannot be \
        changed later, and the primary Manager is never tagged.

        --prompt / --prompt-file hand the new Manager a brief in the same call: \
        the text is written to a brief file and passed to the agent as its first \
        prompt on launch (argv, nothing pasted), after the workspace brief. \
        --prompt-file - reads stdin. The response's `seeded` says whether it rode \
        the launch. --name names the Manager at creation (same rules as \
        rename-session), so it never comes up as "Manager N" and skips the \
        Manager context's rename step.

        --runtime terminal|sdk picks how the Manager's agent runs; omitted, it is \
        the configured runtime for new Managers (`crow agents set \
        --manager-runtime`). sdk needs the SDK runtime on (`crow agents set \
        --sdk-runtime true`) and Claude Code, Codex or OpenCode (the last two \
        where this host can start them on the SDK); an explicit sdk the Manager can't use is \
        refused, and no Manager is created. An SDK Manager has no \
        terminal: it opens in the session view, its prompt is its first \
        message, and `seeded` says whether the agent acknowledged it. --model, \
        --effort and --permission-mode pick how it runs, need the SDK runtime \
        and go only to a Manager on this machine; `crow start-options` lists \
        what each agent takes.

        --host (the machines.picker trial) picks the machine it runs on: \
        this (here, as without it), another of your machines by id or label, \
        or auto for the least-loaded one that can take it (crow machines \
        list --workspace shows the scores). Another machine gets it through \
        Corveil dispatch, pinned to it, and must have taken dispatch for the \
        workspace (crow machine dispatch enable there); it needs --prompt \
        (up to 16 KB), which becomes its first message, and it names and \
        runs the Manager by its own defaults. Automatic never picks a \
        machine whose opt-in Corveil doesn't report; picked by hand, the \
        reply's warning says so. The reply then has dispatched, run_id and \
        host (crow dispatch-status <run_id> follows it). Every pick is \
        logged (crow machines picks). Local-only for another machine or auto.
        """
    )

    @Option(name: .long, help: "Coding agent kind (claude-code, cursor, codex, opencode, antigravity, grok, muse); default agent when omitted")
    var agent: String?

    @Option(name: .long, help: ArgumentHelp(
        "How the Manager's agent runs: terminal or sdk. Defaults to the configured runtime for new Managers.",
        valueName: "terminal|sdk"))
    var runtime: String?

    @Option(name: .long, help: "Workspace to tag the Manager with (name or UUID); when omitted, the calling Manager's workspace, then defaults.managerWorkspace")
    var workspace: String?

    @Option(name: .long, help: "Session name (same rules as rename-session); the lowest unused \"Manager N\" when omitted")
    var name: String?

    @Option(name: .long, help: "First prompt for the new Manager, passed as argv on launch")
    var prompt: String?

    @Option(name: .customLong("prompt-file"), help: "Read the first prompt from a file ('-' for stdin)")
    var promptFile: String?

    @Option(name: .long, help: ArgumentHelp(
        "The machine it runs on: this, a machine id or label, or auto (machines.picker trial)",
        valueName: "machine|auto"))
    var host: String?

    @OptionGroup var tuning: AgentTuningOptions

    public init() {}

    public func validate() throws {
        // Non-empty only — `AgentKind` is an open RawRepresentable that
        // downstream packages extend, so a hardcoded allowlist would go stale
        // (same reasoning as `crow handoff-agent`).
        if let agent, agent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--agent must not be blank (e.g. claude-code, cursor, codex, opencode, antigravity, grok, muse).")
        }
        // Blank would silently fall through to the default over the wire; a
        // missing shell variable should fail loudly instead.
        if let workspace, workspace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--workspace must not be blank — pass a workspace name or UUID.")
        }
        do {
            _ = try ManagerCreation.validatedName(name)
            // --prompt-file is read in run(); its text is checked there.
            _ = try ManagerCreation.validatedPrompt(prompt)
        } catch let error as ManagerCreation.InvalidRequest {
            throw ValidationError(error.description)
        }
        if prompt != nil, promptFile != nil {
            throw ValidationError("Pass --prompt or --prompt-file, not both.")
        }
        if let runtime, !["terminal", "sdk"].contains(runtime) {
            throw ValidationError("runtime must be one of: terminal, sdk")
        }
        try tuning.check()
        if let promptFile, promptFile.isEmpty {
            throw ValidationError("--prompt-file must not be empty — pass a path, or '-' for stdin.")
        }
        if let host, host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--host must not be blank: this, a machine id or label, or auto.")
        }
    }

    /// The first prompt from `--prompt` or `--prompt-file`, validated.
    func resolvedPrompt() throws -> String? {
        let text = try promptFile.map(JobScheduleArgs.readPromptText) ?? prompt
        do {
            return try ManagerCreation.validatedPrompt(text)
        } catch let error as ManagerCreation.InvalidRequest {
            let source = promptFile.map { $0 == "-" ? "stdin" : "'\($0)'" }
            throw ValidationError(source.map { "\(error.description) (from \($0))" } ?? error.description)
        }
    }

    public func run() throws {
        var params: [String: JSONValue] = [:]
        if let agent { params["agent_kind"] = .string(agent) }
        if let workspace { params["workspace"] = .string(workspace) }
        if let name { params["name"] = .string(name) }
        if let runtime { params["runtime"] = .string(runtime) }
        if let text = try resolvedPrompt() { params["prompt"] = .string(text) }
        if let host { params["host"] = .string(host) }
        tuning.add(to: &params)
        // Context for an omitted --workspace (CROW-1386): run from inside a
        // tagged Manager, the new one inherits its workspace. The daemon
        // ignores any session that isn't a tagged extra Manager.
        if let caller = ProcessInfo.processInfo.environment["CROW_SESSION_ID"], !caller.isEmpty {
            params["from_session"] = .string(caller)
        }
        // Spawns a tmux window and launches the agent in it, or (SDK) starts
        // its runner and waits up to 40 s for it to take the prompt.
        let result = try rpc("create-manager", params: params, timeoutSeconds: createManagerTimeout(host: host))
        printJSON(result)
    }
}

/// `crow refresh-tickets` — re-polls the ticket provider now instead of waiting
/// for the next automatic poll. Same behavior as the board's refresh button.
public struct RefreshTickets: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "refresh-tickets",
        abstract: "Re-poll the ticket provider now"
    )

    public init() {}

    public func run() throws {
        // Shells out to gh/glab/Jira across every configured repo.
        let result = try rpc("refresh-tickets", timeoutSeconds: 120)
        printJSON(result)
    }
}

/// `crow quick-action` — pastes the deterministic prompt for a PR next-step
/// into the session's managed agent terminal. Same behavior as the PR badge
/// buttons on a session card. `mergePR` on a GitHub session merges through
/// the daemon instead (CROW-1598).
public struct QuickActionCmd: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "quick-action",
        abstract: "Dispatch a PR quick action into a session's agent terminal",
        discussion: """
        A skipped dispatch is reported as {"dispatched": false, "reason": "…"} with \
        a zero exit code — the RPC succeeded, the session just had no terminal to \
        send to (or no linked PR). Check `dispatched` rather than the exit code. \
        On a GitHub session, mergePR merges through the daemon after re-checking \
        the PR, with no agent involved, and prints {"direct": true, "result": \
        "merged|refused|branch_updating|on_train|merge_failed", …}. Check `result` \
        there: `dispatched` is true only for "merged". --via-agent sends the merge \
        prompt instead. Where the merge train acts (crow merge-train set), mergePR \
        sets the PR to Ship and puts it at the front of the train, which merges it: \
        "on_train", also with --via-agent. Run inside a Crow session \
        ($CROW_SESSION_ID set), the action names that session as its sender (from_session), so the target's \
        attention record counts it under session, not as the operator's.
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Action: \(validQuickActions.joined(separator: ", "))")
    var action: String
    @Option(name: .customLong("head-sha"),
            help: "mergePR only: merge only if the PR's head is still this commit (full or abbreviated SHA)")
    var headSha: String?
    @Flag(name: .customLong("via-agent"),
          help: "mergePR only: send the merge prompt to the agent instead of merging directly")
    var viaAgent: Bool = false

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        try validateQuickAction(action)
        if action != "mergePR", headSha != nil || viaAgent {
            throw ValidationError("--head-sha and --via-agent apply only to --action mergePR")
        }
        if let headSha, !(7...64).contains(headSha.count) || !headSha.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
            throw ValidationError("'\(headSha)' is not a commit SHA")
        }
    }

    /// The `quick-action` params. Run inside a Crow session, the action
    /// names it as its sender (`from_session`, crow#1812).
    func params(environment: [String: String]) -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "session_id": .string(session),
            "action": .string(action),
        ]
        if let headSha { params["head_sha"] = .string(headSha) }
        if viaAgent { params["via_agent"] = .bool(true) }
        if let caller = callerSession(environment) { params["from_session"] = caller }
        return params
    }

    public func run() throws {
        let params = params(environment: ProcessInfo.processInfo.environment)
        let result = try rpc("quick-action", params: params, timeoutSeconds: boardTimeout)
        printJSON(result)
    }
}

/// `crow list-tickets` — the Ticket Board payload, verbatim.
public struct ListTickets: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list-tickets",
        abstract: "List the ticket board (issues, per-status counts, loading state)"
    )

    public init() {}

    public func run() throws {
        let result = try rpc("list-tickets", timeoutSeconds: boardTimeout)
        printJSON(result)
    }
}

/// `crow list-reviews` — the Reviews board payload, verbatim.
public struct ListReviews: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list-reviews",
        abstract: "List requested PR reviews (with unseen count and loading state)"
    )

    public init() {}

    public func run() throws {
        let result = try rpc("list-reviews", timeoutSeconds: boardTimeout)
        printJSON(result)
    }
}

// MARK: - crow dispatch-log

/// `crow dispatch-log` (crow#1805): every start from a ticket link, the web UI's
/// Dispatch log page.
public struct DispatchLogCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "dispatch-log",
        abstract: "List recent starts from ticket links, newest first",
        discussion: """
        Each entry is one URL that New, the board, crow:auto / crow:explore, \
        Scratch or MCP sent through start-work: url, \
        at, origin, explore, status (ok or error), session_id and session_name \
        when it worked, step and message when it didn't, and \
        fallback_session_id / fallback_session_name (or no_fallback_reason) for \
        the fallback Manager a failure was handed to, and cloned_path, the clone \
        start-work made when the repo had none. crowd keeps the \
        last 200 in ~/.local/share/crow/dispatch-log.json, across restarts.
        """
    )

    @Option(name: .long, help: "At most this many entries (default all, up to 200)") var limit: Int?

    public init() {}

    public func validate() throws {
        if let limit, limit <= 0 { throw ValidationError("--limit must be a positive number") }
    }

    /// The `list-dispatch-log` payload, split out so the wire shape is assertable.
    func sentParams() -> [String: JSONValue] {
        limit.map { ["limit": .int($0)] } ?? [:]
    }

    public func run() throws {
        printJSON(try rpc("list-dispatch-log", params: sentParams()))
    }
}
