import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

/// Lets `--clear` parse straight into the model enum: ArgumentParser derives
/// `init?(argument:)` from the `String` raw value and — because `SessionKind` is
/// `CaseIterable` — `allValueStrings`, so the four roles appear in `--help` and in
/// the rejection message, and shell completion works, without the CLI keeping its
/// own copy of the role list.
extension SessionKind: @retroactive ExpressibleByArgument {}

/// Same for `--work-runtime`, `--job-runtime` and `--manager-runtime`:
/// `terminal|sdk` come from the model enum, and a typo is rejected by the
/// parser with the valid values listed (#1614).
extension AgentRuntime: @retroactive ExpressibleByArgument {}

/// Parent command for agent selection: `crow agents <subcommand>`.
///
/// Reads and writes `AppConfig.defaultAgentKind` + `AppConfig.agentsByKind`, and
/// the SDK runtime flag `AppConfig.sdkRuntime` (#1614) — the same fields the web
/// Settings → General "Agent" group edits — over the daemon's
/// RPC socket, so the change lands under the shared config lock and an open web
/// tab picks it up within a couple of seconds (CROW-811).
public struct Agents: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "agents",
        abstract: "Show and change which coding agent Crow launches",
        discussion: """
        Resolution is agentsByKind[<role>] falling back to defaultAgentKind. The \
        four roles are work (coding sessions), review (PR reviews), job \
        (scheduled jobs), and manager (the Manager session).

        Only agents whose CLI binary crowd found at startup can be selected — run \
        `crow agents list` for the set. Changes apply within about one board poll; \
        no restart.

        The SDK runtime flag (experimental, off by default) decides whether new \
        sessions run their agent in a terminal or on the Agent SDK: \
        --sdk-runtime turns it on or off, --work-runtime picks the runtime for \
        new coding sessions while it is on, --job-runtime the runtime for \
        scheduled job runs, and --manager-runtime the one for new Managers. \
        `crow agents runtime-status` says \
        whether this host can run it, and `crow agents auth-status` which \
        Claude account its sessions run as.
        """,
        subcommands: [AgentsList.self, AgentsSet.self, AgentsRuntimeStatus.self, AgentsAuthStatus.self]
    )

    public init() {}
}

public struct AgentsList: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "Show known agents, the configured default, and the agent each role resolves to",
        discussion: """
        `known` lists every agent Crow ships, each flagged `available` — an agent \
        whose binary wasn't on PATH when crowd started is listed but not \
        selectable, so it reads as "not installed" rather than vanishing. \
        `default_agent_kind` and `by_kind` are what you configured; `effective` is \
        what a new session of each role would get.

        `config_readable` is false when config.json exists but could not be \
        decoded — the values shown are then defaults, not your settings.

        `sdk_runtime` is the SDK runtime flag: `enabled`, the stored `by_kind`, \
        and `effective`, the runtime (`terminal` or `sdk`) a new session of each \
        role would get. Every role is `terminal` while the flag is off. \
        `continue_after_restart` says whether Crow asks an SDK session's agent to \
        continue a turn its runner's exit cut short, once it resumes the \
        conversation (on unless you turned it off). `prompt_suggestions` says \
        whether an SDK session suggests your next message after each reply (on \
        unless you turned it off).
        """
    )

    public init() {}

    public func run() throws {
        let result = try rpc("agents-get")
        printJSON(result)
        warnAboutStrandedRoles(result)
    }
}

public struct AgentsRuntimeStatus: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "runtime-status",
        abstract: "Show whether this host can run the Agent SDK runtime: the bundle, Node, Claude Code, Codex, OpenCode, Grok Build and Antigravity",
        discussion: """
        `bundle` is the Agent SDK runtime crowd ships: whether it is present, \
        its protocol, the SDK and Claude Code versions it was built with, and \
        the oldest Codex, OpenCode and Antigravity it accepts (`codex_min`, \
        `opencode_min`, `antigravity_min`), \
        and the oldest Grok Build of each major version (`grok_min`). \
        `node`, `claude`, `codex`, `opencode`, `grok` and `antigravity` are what crowd found on this host (versions only, never \
        paths). `harnesses` says which agents this host can start on it, and \
        `ready` is true when the bundle and Node can run at least one. Node \
        must be 18.14.0 or newer, Codex 0.171.0 or newer, OpenCode 2.6.7 or \
        newer, Grok Build 1.0.122 or a newer 1.x, or 2.0.31 or a newer 2.x, and \
        Antigravity 1.6.1 or newer. A Claude Code older than the SDK's version is a warning, not a failure.

        `codex_account` is Codex's sign-in (signed_in, signed_out or \
        not_required) and its 5-hour and weekly usage, asked of Codex itself \
        (`account/read`); Crow never reads Codex's credential files. Signed \
        out, run `codex login`.

        `opencode_account` is the sign-in of Crow's own OpenCode, which has its \
        own database and shares none of yours: signed_in, environment (only a \
        provider key in an environment variable) or signed_out, and the \
        providers by name. Crow asks OpenCode; it never reads or copies a \
        credential, nor asks for one. `sign_in_command` signs in to Crow's. \
        Signed out, with no model chosen, OpenCode would run a session on a \
        free model it hosts. Crow sends nothing there: each message fails, and \
        says how to sign in or choose a model.

        `grok_account` is Grok Build's sign-in: signed_in, environment (no \
        stored sign-in, but an API key) or signed_out. Crow asks Grok \
        itself which sign-ins it has; it never reads or copies its credential \
        file. Signed out, run `grok login`.

        `antigravity_account` is Antigravity's sign-in: signed_in or \
        signed_out, which Crow asks with `agy login --status`; it never reads \
        its token. Signed out, run `agy login`.

        crowd checks at startup and when config.json changes, and answers from \
        that cache. --refresh checks again now (the `--version` of `claude`, \
        `codex`, `opencode`, `grok` and `agy` can take up to 20 seconds, and the \
        sign-ins up to 15 more, 25 with Antigravity or 35 with Grok Build). Whether a session can start never \
        waits on a sign-in.
        """
    )

    @Flag(name: .long, help: "Check again now instead of answering from the cache")
    var refresh = false

    public init() {}

    public func run() throws {
        let params: [String: JSONValue] = refresh ? ["refresh": .bool(true)] : [:]
        // node --version (5 s), and claude, codex, opencode, grok and agy
        // --version (20 s each) run in parallel, then the sign-in probes (15 s,
        // Antigravity's 25 s, Grok Build's 35 s, in parallel too).
        printJSON(try rpc("agent-runtime-status", params: params, timeoutSeconds: 60))
    }
}

public struct AgentsAuthStatus: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "auth-status",
        abstract: "Show which Claude account Agent SDK sessions run as, and whether it is signed in",
        discussion: """
        One row per Claude account: `default` (the login shell's \
        CLAUDE_CONFIG_DIR, or ~/.claude), plus one per distinct \
        CLAUDE_CONFIG_DIR a workspace sets in its sessionEnv. Rows are named \
        after their workspaces, never paths. Each has `signed_in`, `method` \
        (subscription, api_key, bedrock, custom_endpoint or null), `label` \
        (e.g. "Claude Max Subscription"), `email` and plan `usage` (null when \
        unavailable).

        crowd runs `claude auth status --json` and asks the Agent SDK \
        runtime's probe for the account; it never reads a credential. Answers \
        are cached for a minute. --refresh checks again now (up to a minute).

        To sign in or out, run `claude auth login` / `claude auth logout` (with \
        the account's CLAUDE_CONFIG_DIR), or use Settings → Integrations → \
        Claude Code.
        """
    )

    @Flag(name: .long, help: "Check again now instead of answering from the cache")
    var refresh = false

    public init() {}

    public func run() throws {
        let params: [String: JSONValue] = refresh ? ["refresh": .bool(true)] : [:]
        // Per account, in parallel: `claude auth status` (30 s) then the probe (35 s).
        printJSON(try rpc("claude-auth-status", params: params, timeoutSeconds: 90))
    }
}

public struct AgentsSet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Change the default agent, a per-role override, or the SDK runtime flag",
        discussion: """
        Only the flags you pass change; at least one is required.

        --sdk-runtime true|false is the global SDK runtime opt-in (experimental, \
        off by default). --work-runtime terminal|sdk is the runtime new coding \
        sessions get while it is on, --review-runtime terminal|sdk the runtime \
        new PR reviews get (a review on the SDK loads none of the pull request's \
        own .claude/ config), --job-runtime terminal|sdk the runtime of \
        scheduled job runs whose job doesn't pick one (`crow job edit \
        --runtime`), and --manager-runtime terminal|sdk the one new Managers \
        (the primary Manager, when it is first created, included) get. Coding \
        sessions, reviews, scheduled jobs and Managers can run on the SDK in \
        this release with Claude Code, Codex or OpenCode, and coding sessions \
        with Grok Build or Antigravity too (all but Claude Code where `crow agents \
        runtime-status` says this host can start them); \
        anything else stays in a terminal. --sdk-continue-after-restart true|false decides whether, \
        after an SDK session's runner exits mid-turn and Crow resumes the \
        conversation, Crow asks the agent to continue the cut turn (on by \
        default; at most 3 times in 5 minutes). Off, the session waits for your \
        next message. --sdk-prompt-suggestions true|false decides whether an SDK \
        session suggests your next message after each reply, shown grayed out in \
        its message box (on by default; each suggestion is a small extra model \
        call). It applies to runners started after the change.

        --opencode-jobs-without-asking true|false and \
        --opencode-managers-without-asking true|false let OpenCode's scheduled \
        jobs, or its Managers, on the SDK runtime run every command and edit \
        without asking you (both off by default). OpenCode has no sandbox, so \
        nothing else holds such an agent back. The auto permission mode settings \
        don't turn them on: without one, a job or Manager that needs an approval \
        waits for you in the Inbox. On, new ones start in Auto, and a running one \
        can be put in Auto. Off again, a session in Auto asks from its next turn. \
        Reviews always ask.

        --clear <role> removes that role's override so the role falls back to the \
        default; repeat the flag per role. Setting and clearing the same role in \
        one call is rejected.

        An agent kind that is not currently available is rejected and nothing is \
        written — run `crow agents list` for the set. Note availability is decided \
        when crowd starts, so a newly installed agent needs a daemon restart before \
        it can be selected.
        """
    )

    // `default` is a Swift keyword, so the property can't carry the flag name.
    @Option(name: .customLong("default"), help: "Agent for sessions with no per-role override")
    var defaultAgent: String?

    @Option(name: .long, help: "Agent for new coding sessions")
    var work: String?
    @Option(name: .long, help: "Agent for PR-review sessions")
    var review: String?
    @Option(name: .long, help: "Agent for scheduled-job sessions")
    var job: String?
    @Option(name: .long, help: "Agent for the Manager session")
    var manager: String?

    @Option(
        name: .long, parsing: .singleValue,
        help: "Role whose override to remove, falling back to the default (repeatable)")
    var clear: [SessionKind] = []

    @Option(
        name: .customLong("sdk-runtime"),
        help: "Turn the experimental SDK runtime flag on or off (true|false)")
    var sdkRuntime: Bool?

    @Option(
        name: .customLong("work-runtime"),
        help: "Runtime for new coding sessions while the SDK runtime flag is on")
    var workRuntime: AgentRuntime?

    @Option(
        name: .customLong("review-runtime"),
        help: "Runtime for new PR reviews while the SDK runtime flag is on")
    var reviewRuntime: AgentRuntime?

    @Option(
        name: .customLong("job-runtime"),
        help: "Runtime for scheduled job runs while the SDK runtime flag is on (a job's --runtime overrides it)")
    var jobRuntime: AgentRuntime?

    @Option(
        name: .customLong("manager-runtime"),
        help: "Runtime for new Managers while the SDK runtime flag is on")
    var managerRuntime: AgentRuntime?

    @Option(
        name: .customLong("sdk-continue-after-restart"),
        help: "Continue an SDK session's turn after its runner exits mid-turn (true|false)")
    var sdkContinueAfterRestart: Bool?

    @Option(
        name: .customLong("sdk-prompt-suggestions"),
        help: "Suggest your next message after each reply in an SDK session (true|false)")
    var sdkPromptSuggestions: Bool?

    @Option(
        name: .customLong("opencode-jobs-without-asking"),
        help: "Let OpenCode's scheduled jobs on the SDK runtime run everything without asking (true|false). OpenCode has no sandbox")
    var opencodeJobsWithoutAsking: Bool?

    @Option(
        name: .customLong("opencode-managers-without-asking"),
        help: "Let OpenCode's Managers on the SDK runtime run everything without asking (true|false). OpenCode has no sandbox")
    var opencodeManagersWithoutAsking: Bool?

    public init() {}

    /// The four role flags as (role, kind) pairs, in `SessionKind` declaration
    /// order so messages and the emitted payload are stable.
    ///
    /// Kinds are trimmed here so a shell-quoting slip (`--work "codex "`) is
    /// treated as the kind the user meant rather than sent verbatim and bounced
    /// by the daemon as "'codex ' is not an available agent" — an error that
    /// points at availability when the real problem is a stray space. The
    /// trimmed value is what `validate()` blank-checks and what `run()` sends,
    /// so the two can't disagree.
    private var overrides: [(role: SessionKind, kind: String)] {
        [(SessionKind.work, work), (.review, review), (.job, job), (.manager, manager)]
            .compactMap { role, kind in
                kind.map { (role, $0.trimmingCharacters(in: .whitespaces)) }
            }
    }

    /// `--default`, trimmed on the same rationale as `overrides`.
    private var trimmedDefaultAgent: String? {
        defaultAgent?.trimmingCharacters(in: .whitespaces)
    }

    public func validate() throws {
        // Conflict first: `--review codex --clear review` satisfies the emptiness
        // check below, so checking that first would bury the real mistake behind a
        // message that never mentions --clear.
        let clearing = Set(clear)
        let conflicts = overrides.map(\.role).filter(clearing.contains).map(\.rawValue)
        guard conflicts.isEmpty else {
            throw ValidationError(
                "Cannot set and clear the same role: "
                    + conflicts.map { "--\($0) conflicts with --clear \($0)" }
                        .joined(separator: ", ") + ".")
        }
        guard defaultAgent != nil || !overrides.isEmpty || !clear.isEmpty
            || sdkRuntime != nil || workRuntime != nil || reviewRuntime != nil || jobRuntime != nil
            || managerRuntime != nil
            || sdkContinueAfterRestart != nil || sdkPromptSuggestions != nil
            || opencodeJobsWithoutAsking != nil || opencodeManagersWithoutAsking != nil
        else {
            throw ValidationError(
                "Nothing to set — provide --default, one of --work/--review/--job/--manager, "
                    + "--clear <role>, --sdk-runtime, --work-runtime, --review-runtime, --job-runtime, "
                    + "--manager-runtime, --sdk-continue-after-restart, --sdk-prompt-suggestions, "
                    + "--opencode-jobs-without-asking or --opencode-managers-without-asking.")
        }
        // A blank kind would reach the daemon as "" and come back as "'' is not an
        // available agent", which points at the wrong thing. Deliberately NOT
        // validating the kind itself here: the valid set is whatever crowd
        // registered at boot (binary-dependent), and `AgentKind` is an open struct
        // with no closed case list to check against. The daemon's registry is the
        // single gate, same as `crow new-session --agent`.
        if let trimmedDefaultAgent, trimmedDefaultAgent.isEmpty {
            throw ValidationError("--default must not be blank.")
        }
        for (role, kind) in overrides where kind.isEmpty {
            throw ValidationError("--\(role.rawValue) must not be blank.")
        }
    }

    /// The `agents-set` payload these flags produce. Split out of `run()` so the
    /// wire shape — trimming, the role->kind map, clear dedup — is assertable
    /// without a socket.
    func sentParams() -> [String: JSONValue] {
        var params: [String: JSONValue] = [:]
        if let trimmedDefaultAgent { params["default_agent_kind"] = .string(trimmedDefaultAgent) }
        if !overrides.isEmpty {
            var byKind: [String: JSONValue] = [:]
            for (role, kind) in overrides { byKind[role.rawValue] = .string(kind) }
            params["by_kind"] = .object(byKind)
        }
        if !clear.isEmpty {
            // Deduped and re-ordered to declaration order: `--clear work --clear
            // work` sends one entry. The server is idempotent either way, but a
            // duplicated echo in an error message reads like a bug.
            let unique = Set(clear)
            params["clear"] = .array(
                SessionKind.allCases.filter(unique.contains).map { .string($0.rawValue) })
        }
        if let sdkRuntime { params["sdk_runtime_enabled"] = .bool(sdkRuntime) }
        var runtimeByKind: [String: JSONValue] = [:]
        if let workRuntime { runtimeByKind[SessionKind.work.rawValue] = .string(workRuntime.rawValue) }
        if let reviewRuntime { runtimeByKind[SessionKind.review.rawValue] = .string(reviewRuntime.rawValue) }
        if let jobRuntime { runtimeByKind[SessionKind.job.rawValue] = .string(jobRuntime.rawValue) }
        if let managerRuntime { runtimeByKind[SessionKind.manager.rawValue] = .string(managerRuntime.rawValue) }
        if !runtimeByKind.isEmpty { params["sdk_runtime_by_kind"] = .object(runtimeByKind) }
        if let sdkContinueAfterRestart { params["sdk_continue_after_restart"] = .bool(sdkContinueAfterRestart) }
        if let sdkPromptSuggestions { params["sdk_prompt_suggestions"] = .bool(sdkPromptSuggestions) }
        if let opencodeJobsWithoutAsking { params["opencode_jobs_without_asking"] = .bool(opencodeJobsWithoutAsking) }
        if let opencodeManagersWithoutAsking {
            params["opencode_managers_without_asking"] = .bool(opencodeManagersWithoutAsking)
        }
        return params
    }

    public func run() throws {
        let result = try rpc("agents-set", params: sentParams())
        printJSON(result)
        warnAboutStrandedRoles(result)
    }
}

/// Warn when a role resolves to an agent this daemon can't launch.
///
/// The resolution itself is honest — that kind is exactly what a new session of
/// that role would persist. But nothing will start it: `AgentRegistry.registeredKind`
/// gates only *requested* kinds, so a **configured** kind whose binary left PATH
/// (or that was set before a daemon restart dropped it) sails through and the
/// session lands unlaunchable. Goes to stderr so stdout stays pure JSON.
func warnAboutStrandedRoles(_ result: [String: JSONValue]) {
    guard let agents = result["agents"]?.objectValue,
        let known = agents["known"]?.arrayValue,
        let effective = agents["effective"]?.objectValue
    else { return }
    // Only the launchable rows: `known` now also carries agents the daemon knows
    // about but couldn't find on PATH (#879/#880), and resolving to one of those
    // is exactly the case worth warning about.
    let kinds = Set(
        known
            .filter { $0.objectValue?["available"]?.boolValue == true }
            .compactMap { $0.objectValue?["kind"]?.stringValue })
    // An empty registry means the daemon registered nothing at all (or is an older
    // build); warning on all four roles then is noise, not signal.
    guard !kinds.isEmpty else { return }
    for (role, value) in effective.sorted(by: { $0.key < $1.key }) {
        guard let kind = value.stringValue, !kinds.contains(kind) else { continue }
        warn(
            "\(role) resolves to '\(kind)', which is not available on this daemon — "
                + "sessions of that kind will not launch. Install its CLI and restart crowd, "
                + "or run: crow agents set --\(role) <kind>")
    }
}
