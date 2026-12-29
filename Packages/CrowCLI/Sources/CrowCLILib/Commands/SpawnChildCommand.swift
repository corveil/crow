import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

/// `crow spawn-child` (crow#1823): start a ticketless child session that owns
/// one PR.
public struct SpawnChild: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "spawn-child",
        abstract: "Start a ticketless child session that owns one PR",
        discussion: """
        One session, one PR: Crow's automation watches one PR per session. When \
        the work needs a second PR, start a child for it instead of opening it \
        in this session. The child is a work session with no ticket, on \
        the SDK runtime, with this session as its parent.

        --repo REPO --task TEXT starts new work: a worktree \
        {devRoot}/{workspace}/{repo}-{slug} on feature/{slug} off the default \
        branch (or --base-branch), the slug made from the task, -2, -3 on a \
        collision. The repo must be cloned in the workspace. The PR the child \
        opens is linked to it by its branch.

        --pr URL hands an open pull request to a child: the worktree \
        {devRoot}/{workspace}/{repo}-pr-{number}-{slug} on the PR's branch, and \
        the PR as the child's pr link from the start. If the branch is checked \
        out in one of the parent's other worktrees, the child takes that \
        worktree over. Refused for a fork, a closed PR, a PR another live \
        session already holds, and a branch checked out anywhere else.

        --parent defaults to $CROW_SESSION_ID, so a session's agent spawns its \
        own child with no extra flags; --workspace defaults to the parent's. \
        When --parent names a session other than the one this runs in (a \
        Manager or the operator accepting a second-PR offer), crowd tells that \
        session's agent when the child takes over one of its worktrees, and \
        the output's parent_notice says whether it was told (sent, queued or \
        not_sent). The child runs Claude Code, and inherits the parent's model and \
        effort when the parent runs it too. --agent, --model, --effort and --permission-mode override them \
        (crow start-options lists what each agent takes). A child's mode never \
        allows more than its parent's. A parent \
        may have defaults.maxLiveChildren live spawned children (5; crow \
        defaults set --max-live-children). Needs the SDK runtime on for work \
        sessions. Run outside a session with no --parent, it starts a \
        top-level ticketless session (name its --workspace).

        --host (the machines.picker trial, crow#1941) picks the machine a \
        session with no parent runs on: this, another of your machines by \
        label or id, or auto. It needs --workspace, --repo and --task, and \
        takes no --parent: run inside a session, --host doesn't make that \
        session the parent. This machine starts it as without --host. Another \
        machine gets a ticketless work run through Corveil dispatch, pinned to \
        it, with the repo as owner/repo (from its clone's origin here, or as \
        given) and the task as its prompt, which it starts with its own \
        spawn-child; the output is the run (run_id, dispatched, host), and \
        crow dispatch-status <run_id> follows it. That machine needs the SDK \
        runtime on for work sessions, the repo tracked by the workspace, and a \
        clone of it in the workspace's folder, which Crow can't see from here, \
        so auto keeps the session on this machine. Every pick goes to the pick \
        log (crow machines picks).

        Crow tells the parent about the child with one "[crow] Child ..." line \
        in a message when the child's run ends, its PR merges or closes, or it \
        opens a question or an approval, at most one line per child every \
        defaults.childNoticeMinutes (10). A parent that is working gets it \
        after its turn; one whose runner is stopped is resumed for it. \
        --no-notify turns that off for this child.

        The output is the new session: session_id, name, worktree_path, \
        branch, parent_session_id, notify_parent, permission_mode, \
        agent_started and, with --pr, pr_url and pr_link_id.
        """
    )

    @Option(name: .long, help: "Parent session UUID (default: $CROW_SESSION_ID)") var parent: String?
    @Option(name: .long, help: "Workspace repo the child works in (with --task)") var repo: String?
    @Option(name: .long, help: "What the child should do: its first message (with --repo)") var task: String?
    @Option(name: .long, help: "An open GitHub pull request for the child to own") var pr: String?
    @Option(name: .long, help: "Workspace name or UUID (default: the parent's)") var workspace: String?
    @Option(name: .long, help: "Session name (default: the worktree folder's)") var name: String?
    @Option(name: .customLong("base-branch"), help: "Branch a --task starts from (default: the repo's default branch)")
    var baseBranch: String?
    @Option(
        name: .long,
        help: "Machine a session with no parent runs on: this, a machine label or id, or auto (machines.picker trial)")
    var host: String?
    @OptionGroup var agentOptions: AgentStartOptions
    @Flag(
        name: .customLong("no-notify"),
        help: "Don't tell the parent when this child's run ends, its PR merges or closes, or it needs a person")
    var noNotify: Bool = false

    public init() {}

    func trimmed(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    public func validate() throws {
        switch (trimmed(task), trimmed(pr)) {
        case (nil, nil):
            throw ValidationError("Pass --repo and --task for new work, or --pr <url> for an open pull request.")
        case (.some, .some):
            throw ValidationError("Pass --task or --pr, not both: a child owns one PR.")
        case (.some, nil):
            guard trimmed(repo) != nil else { throw ValidationError("--task needs --repo: the repo the child works in.") }
        case (nil, .some):
            guard trimmed(repo) == nil else { throw ValidationError("--repo goes with --task; a PR names its own repo.") }
            guard trimmed(baseBranch) == nil else {
                throw ValidationError("--base-branch goes with --task; a PR's child checks out the PR's branch.")
            }
        }
        try agentOptions.check()
        if let parent = trimmed(parent), UUID(uuidString: parent) == nil {
            throw ValidationError("--parent must be a session UUID.")
        }
        if let host {
            guard trimmed(host) != nil else {
                throw ValidationError("--host must not be blank: this, a machine id or label, or auto.")
            }
            guard trimmed(parent) == nil else {
                throw ValidationError("--host starts a session with no parent: leave --parent out.")
            }
            guard trimmed(task) != nil else {
                throw ValidationError("--host goes with --repo and --task: a session for an open PR starts on this machine.")
            }
            guard trimmed(workspace) != nil else {
                throw ValidationError("--host needs --workspace: the workspace the session opens in.")
            }
        }
    }

    /// The `spawn-child` payload, split out so the wire shape is assertable.
    /// Without --parent, the session it runs in ($CROW_SESSION_ID) is the
    /// parent. With a --parent that isn't that session, the parent's agent
    /// didn't run this and won't see the answer's `warning`, so crowd is
    /// asked to tell it about a takeover (`notify_takeover`, crow#1833), as the
    /// Inbox's Spawn a child does. With --host, no parent: the session it runs
    /// in isn't made one (crow#1941).
    func sentParams(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: JSONValue] {
        var params: [String: JSONValue] = [:]
        if let host = trimmed(host) {
            params["host"] = .string(host)
        } else if let parent = trimmed(parent) {
            params["parent_session_id"] = .string(parent)
            let own = callerSession(environment)?.stringValue.flatMap(UUID.init(uuidString:))
            if UUID(uuidString: parent) != own { params["notify_takeover"] = .bool(true) }
        } else if let caller = callerSession(environment) {
            params["parent_session_id"] = caller
        }
        if let task = trimmed(task) { params["task"] = .string(task) }
        if let repo = trimmed(repo) { params["repo"] = .string(repo) }
        if let pr = trimmed(pr) { params["pr_url"] = .string(pr) }
        if let workspace = trimmed(workspace) { params["workspace"] = .string(workspace) }
        if let name = trimmed(name) { params["name"] = .string(name) }
        if let baseBranch = trimmed(baseBranch) { params["base_branch"] = .string(baseBranch) }
        agentOptions.add(to: &params)
        if noNotify { params["notify"] = .bool(false) }
        return params
    }

    public func run() throws {
        // A git fetch, a worktree add and the SDK runner's start (up to its
        // own limit, 160 s for Grok Build) can take a while. With --host, so can the gateway's key
        // read, its machines and the send (15 s each).
        let result = try rpc("spawn-child", params: sentParams(), timeoutSeconds: 300)
        printJSON(result)
        if let warning = result["warning"]?.stringValue { warn(warning) }
    }
}
