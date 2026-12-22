import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// What a `crow-session` run asks this machine to start, once every local
/// check passed (crow#1824).
struct DispatchPlan: Sendable, Equatable {
    var mode: MachineDispatchMode
    var workspace: String
    /// The issue or pull request URL, rebuilt from its validated parts.
    var url: String?
    /// A manager run's prompt, or a ticketless work run's task.
    var prompt: String?
    /// The agent a manager run named. Work and review runs use this
    /// machine's configured agent.
    var agent: String?
    /// The merge mode to set on a work session once it exists (crow#1817).
    var autonomy: SessionAutonomy?
    /// Whether the operator must approve it in the Inbox first.
    var needsApproval: Bool
    /// A ticketless work run's repo (`owner/repo`), which `spawn-child`
    /// starts a session on in ``workspace`` (crow#1823).
    var repo: String? = nil

    /// A work run with a task and a repo instead of an issue.
    var ticketless: Bool { mode == .work && repo != nil }

    /// The RPC that starts it, in its guarded mode.
    var rpc: String {
        switch mode {
        case .work where ticketless: return "spawn-child"
        case .work, .explore: return "work-on-issue"
        case .review: return "start-review"
        case .manager: return "create-manager"
        }
    }

    /// Whether the session's id comes back from the RPC. `work-on-issue`
    /// returns before the session exists, so crowd watches for it.
    var sessionIDFromRPC: Bool { mode == .review || mode == .manager || ticketless }
}

/// Where a session would land on this machine, read from the workspace
/// folders: injected, so the policy stays a function of its context.
struct DispatchPlacement: Sendable {
    /// The workspace `start-work` places the issue at `url` in, by
    /// ``StartWorkPlacement/resolve(ticket:config:devRoot:clones:)``: the
    /// one `work-on-issue` opens it in. Nil when it can't place it at all.
    var workspaceForIssue: @Sendable (_ url: String) -> String?
    /// Whether `workspace`'s folder holds a clone `spawn-child` takes for
    /// `repo` (`owner/repo`): one in a folder named after the repo, or one
    /// whose `origin` is that repo.
    var hasClone: @Sendable (_ workspace: String, _ repo: String) -> Bool

    /// The workspace folders under `devRoot`, as `start-work` and
    /// `spawn-child` scan them.
    static func live(devRoot: String, config: AppConfig) -> DispatchPlacement {
        DispatchPlacement(
            workspaceForIssue: { url in
                let gitLabHosts = Set(config.workspaces.compactMap { $0.host?.lowercased() }.filter { !$0.isEmpty })
                guard let ticket = try? StartWork.parseTicketURL(url, gitLabHosts: gitLabHosts) else { return nil }
                var clones: [UUID: [StartWorkClone]] = [:]
                for workspace in config.workspaces {
                    clones[workspace.id] = StartWorkCloneScan.scan("\(devRoot)/\(workspace.name)")
                }
                return (try? StartWorkPlacement.resolve(
                    ticket: ticket, config: config, devRoot: devRoot, clones: clones))?.workspace.name
            },
            hasClone: { workspace, repo in
                let folder = (repo as NSString).lastPathComponent.lowercased()
                return StartWorkCloneScan.scan("\(devRoot)/\(workspace)").contains { clone in
                    guard clone.isUsable else { return false }
                    return clone.name.lowercased() == folder || clone.remote?.slug == repo.lowercased()
                }
            })
    }
}

/// What to do with one listed run.
enum DispatchDecision: Sendable, Equatable {
    /// Every check passed: claim it and start it now.
    case start(DispatchPlan)
    /// Every check passed, but it waits for the operator's Approve.
    case approve(DispatchPlan)
    /// A check failed. A run pinned to this machine is claimed and failed
    /// with `reason`; a run routed by workspace is left for another machine.
    case refuse(check: String, reason: String)
    /// Not a run this machine acts on at all (another kind, already claimed,
    /// pinned to another machine). Left alone, unlogged.
    case skip
    /// Can't be decided yet: whose key this destination's is isn't known
    /// (its `whoami` hasn't answered since the key was read or rejected, or
    /// since dispatch was turned back on). Neither claimed nor left for
    /// another machine: the next poll, which asks `whoami` first, decides it.
    /// A run gets one attempt, so an owner's run is never failed for this.
    case wait(reason: String)
}

/// The facts a decision reads, gathered fresh for each poll.
struct DispatchPolicyContext: Sendable {
    var machineID: String
    var settings: MachineDispatchSettings
    /// The Corveil user the destination's key belongs to (`whoami`). Nil
    /// when it isn't known: every run then waits (``DispatchDecision/wait(reason:)``),
    /// neither started nor refused.
    var userID: String?
    /// The workspaces the destination this run was listed from serves: one
    /// org's gateway and key (ADR 0020). A run may only start a session in
    /// one of these, so a run queued in one org never starts a session on
    /// another org's gateway. Required, so no caller can leave it out.
    var destinationWorkspaces: [String]
    /// The workspaces this machine's other destinations serve for the same
    /// org: the same Corveil, and the same `org_id` by `whoami` (or one not
    /// known yet). Corveil lists a run under every key the requester has in
    /// its org, so a run for one of these is left to that destination's
    /// poll rather than refused here. Empty by default: refuse.
    var sameOrgWorkspaces: [String] = []
    var config: AppConfig
    /// Where `work-on-issue` and `spawn-child` would put the session.
    var placement: DispatchPlacement
    /// The agent kinds installed here.
    var installedAgents: [String]
    /// Sessions dispatched through this run's destination (its org's
    /// gateway) that started in the last hour, plus its runs claimed and
    /// still starting (``DispatchLedger/budgetCount(since:destinationID:)``).
    /// Never another destination's: one org's runs don't spend another's
    /// budget.
    var startsLastHour: Int
}

/// The local checks every run passes before crowd claims it (crow#1824),
/// whatever Corveil already checked: Corveil's caps filter only lists runs,
/// and a bug there must still meet this machine's own allowlist.
enum MachineDispatchPolicy {
    /// The source Corveil stamps on the owner's own `POST /api/crow/dispatch`.
    static let interactiveSource = "interactive"

    /// Why a review run that names an agent is refused. The same words
    /// whatever this machine's workspaces set.
    static let reviewAgentReason = "start-review picks a review's agent itself (with cross-model review it can take "
        + "the other model family from the pull request's work session), so a review run can't name one; "
        + "send it without an agent"

    /// Why a run waits while its destination's key's owner isn't known.
    static let ownerUnknownReason = "this machine doesn't know whose its Corveil key is right now: the gateway's "
        + "whoami hasn't answered since the key was read or rejected, or since dispatch was turned back on"

    static func decide(_ run: CrowSessionRun, context: DispatchPolicyContext) -> DispatchDecision {
        guard run.kind == CrowSessionRun.kind, run.status == "queued", run.attempts == 0 else { return .skip }
        if let host = run.pinnedHost, host.lowercased() != context.machineID.lowercased() { return .skip }
        // Whose key this is must be known before anything is decided: a run
        // gets one attempt, so one refused now could never be sent again.
        guard let user = context.userID?.lowercased() else { return .wait(reason: ownerUnknownReason) }
        guard run.hasInput else { return .refuse(check: "request", reason: "the run carries no request") }
        let settings = context.settings

        // The owner's own request, and nobody else's: Corveil stamps
        // `requested_by` from the credential that queued it.
        guard let requester = run.requestedBy?.lowercased(), requester == user else {
            return .refuse(check: "requester", reason:
                "it was requested by someone other than the person this machine is registered to")
        }

        guard let workspace = run.workspace else {
            return .refuse(check: "workspace", reason: "it names no workspace")
        }
        guard settings.workspaces.contains(workspace) else {
            return .refuse(check: "workspace", reason:
                "this machine doesn't take dispatched sessions for workspace \(clip(workspace))")
        }
        guard context.config.workspaces.contains(where: { $0.name == workspace }) else {
            return .refuse(check: "workspace", reason: "workspace \(clip(workspace)) isn't configured on this machine")
        }
        // The org the run came from is the destination it was listed from.
        // Its caps only route runs for that destination's workspaces, but a
        // run pinned to this machine can name any workspace, and starting it
        // would run a session on another org's gateway under this org's run.
        guard context.destinationWorkspaces.contains(workspace) else {
            // Another key of the same org serves it (workspaces with their
            // own keys): that key's poll lists the run too and takes it.
            if context.sameOrgWorkspaces.contains(workspace) { return .skip }
            return .refuse(check: "workspace", reason:
                "workspace \(clip(workspace)) isn't served by the Corveil gateway this run was queued on")
        }

        guard let rawMode = run.mode, let mode = MachineDispatchMode(rawValue: rawMode.lowercased()) else {
            return .refuse(check: "mode", reason: "it asks for an unknown mode \(clip(run.mode ?? "(none)"))")
        }
        guard settings.kinds.contains(mode) else {
            return .refuse(check: "mode", reason: "this machine doesn't take \(mode.rawValue) sessions")
        }

        var plan = DispatchPlan(
            mode: mode, workspace: workspace, url: nil, prompt: nil, agent: nil, autonomy: nil,
            needsApproval: run.source != interactiveSource || settings.requireApproval)
        // A work run with a prompt in place of an issue is ticketless.
        let ticketless = mode == .work && run.prompt != nil

        if let agent = run.agent {
            guard context.installedAgents.contains(agent) else {
                return .refuse(check: "agent", reason: "agent \(clip(agent)) isn't installed on this machine")
            }
            if let reason = agentRefusal(
                agent, mode: mode, ticketless: ticketless, settings: settings, config: context.config) {
                return .refuse(check: "agent", reason: reason)
            }
            if mode == .manager { plan.agent = agent }
        }

        // The merge mode is set on a work session once it exists. One this
        // machine can't read or set is refused, never dropped: the sender
        // asked for it and would get a session without it.
        if run.autonomyJSON != nil {
            guard mode == .work || mode == .explore else {
                return .refuse(check: "autonomy", reason: "autonomy applies to work sessions, not \(mode.rawValue) runs")
            }
            guard let word = run.autonomyMode, let autonomy = SessionAutonomy(argument: word) else {
                return .refuse(check: "autonomy", reason:
                    "it asks for an autonomy this machine doesn't know (\(clip(run.autonomyMode ?? run.autonomyJSON ?? ""))): "
                        + "full-send or full-stop")
            }
            // With session.autonomy off, set-autonomy stores the mode but it
            // does nothing: the session would follow the ordinary merge
            // rules. A new session has no per-session override, so the
            // machine's flag decides.
            guard ExperimentFlags.isOn(.sessionAutonomy, in: context.config) else {
                return .refuse(check: "autonomy", reason:
                    "it asks for \(autonomy.displayName), but the session.autonomy trial is off on this machine, "
                        + "so the mode would do nothing (crow flag on session.autonomy)")
            }
            plan.autonomy = autonomy
        }

        switch mode {
        case .work where ticketless:
            guard let prompt = run.prompt, run.ticketURL == nil, run.prURL == nil else {
                return .refuse(check: "request", reason: "a work run takes a ticket_url, or a prompt with a repo, not both")
            }
            switch ticketlessRepo(run.repo, workspace: workspace, context: context) {
            case .success(let repo): plan.repo = repo
            case .failure(let refusal): return .refuse(check: refusal.check, reason: refusal.message)
            }
            if let problem = MCPSpawnGuard.promptProblem(prompt) {
                return .refuse(check: "prompt", reason: problem)
            }
            plan.prompt = prompt
        case .work, .explore:
            if run.prompt != nil {
                return .refuse(check: "request", reason:
                    "an explore run needs an issue (ticket_url); only a work run can be ticketless")
            }
            guard let raw = run.ticketURL, run.prURL == nil else {
                return .refuse(check: "request", reason: "a \(mode.rawValue) run needs a ticket_url")
            }
            switch trackedURL(raw, kind: .issue, workspace: workspace, config: context.config) {
            case .success(let url): plan.url = url
            case .failure(let refusal): return .refuse(check: "url", reason: refusal.message)
            }
            // `work-on-issue` takes the issue to the workspace that claims
            // its repo only when that workspace's folder holds a clone of
            // it; otherwise to the one workspace that does, whichever org's
            // gateway it is on. So the run's workspace must be where
            // `start-work` places it now. The other workspace isn't named.
            guard let url = plan.url, context.placement.workspaceForIssue(url) == workspace else {
                return .refuse(check: "workspace", reason:
                    "this issue wouldn't open in workspace \(clip(workspace)) on this machine: Crow opens an issue "
                        + "in the workspace that claims its repo only when that workspace's folder holds a clone of it")
            }
        case .review:
            guard let raw = run.prURL, run.ticketURL == nil, run.prompt == nil else {
                return .refuse(check: "request", reason: "a review run needs a pr_url")
            }
            switch trackedURL(raw, kind: .pullRequest, workspace: workspace, config: context.config) {
            case .success(let url): plan.url = url
            case .failure(let refusal): return .refuse(check: "url", reason: refusal.message)
            }
        case .manager:
            guard let prompt = run.prompt, run.ticketURL == nil, run.prURL == nil else {
                return .refuse(check: "request", reason: "a manager run needs a prompt")
            }
            if let problem = MCPSpawnGuard.promptProblem(prompt) {
                return .refuse(check: "prompt", reason: problem)
            }
            plan.prompt = prompt
        }

        // The hourly budget binds what starts on its own. A run that waits
        // for approval is held by the operator instead, so it is counted
        // when approved, not refused here. The count is this gateway's only,
        // so the reason never shows another org's activity.
        if !plan.needsApproval, context.startsLastHour >= settings.perHour {
            return .refuse(check: "hourly-budget", reason:
                "this machine started or is starting \(context.startsLastHour) sessions dispatched through this "
                    + "gateway in the last hour (its limit is \(settings.perHour) per gateway)")
        }
        return plan.needsApproval ? .approve(plan) : .start(plan)
    }

    /// Why a run of `mode` naming `agent` is refused here, or nil. Whether
    /// the agent is installed is checked apart. `crow machines list --agent`
    /// checks this machine against it too (crow#1832).
    static func agentRefusal(
        _ agent: String, mode: MachineDispatchMode, ticketless: Bool, settings: MachineDispatchSettings,
        config: AppConfig
    ) -> String? {
        guard settings.agents.isEmpty || settings.agents.contains(agent) else {
            return "this machine doesn't take dispatched sessions for agent \(clip(agent))"
        }
        switch mode {
        case .manager:
            return nil
        case .review:
            // `start-review` picks the review's agent itself: the machine's
            // review agent, or with cross-model review the other model
            // family from the pull request's work session, whichever
            // workspace that session is in. So a review run can't name one.
            // The refusal reads no workspace's settings, so no org's config
            // refuses another org's run or shows in its reason.
            return reviewAgentReason
        case .work, .explore:
            // `work-on-issue` starts the agent the machine is configured for,
            // and `spawn-child` starts Claude Code; a run can't pick another.
            let configured = ticketless ? AgentKind.claudeCode.rawValue : config.agentKind(for: .work).rawValue
            guard agent != configured else { return nil }
            return "this machine starts \(ticketless ? "ticketless " : "")\(mode.rawValue) sessions with "
                + "\(configured); only a manager run can name its agent"
        }
    }

    /// Why a check failed, for a helper that returns one of several checks.
    struct CheckFailure: Error, Equatable {
        let check: String
        let message: String
    }

    /// A ticketless work run's repo (crow#1823), when this machine can start
    /// one: the `threads.children` trial and the SDK runtime for work
    /// sessions on (`spawn-child` needs both), the repo an `owner/repo`
    /// tracked by the run's own workspace, and a clone of it in that
    /// workspace's folder. `spawn-child` is told the workspace, so the
    /// session opens in it and nowhere else.
    static func ticketlessRepo(
        _ raw: String?, workspace: String, context: DispatchPolicyContext
    ) -> Result<String, CheckFailure> {
        let config = context.config
        guard ExperimentFlags.isOn(.threadsChildren, in: config) else {
            return .failure(CheckFailure(check: "ticketless", message:
                "a work run with a prompt and no issue starts a ticketless session, which needs the "
                    + "threads.children trial on this machine (crow flag on threads.children)"))
        }
        guard config.sdkRuntime.runtime(for: .work) == .sdk else {
            return .failure(CheckFailure(check: "ticketless", message:
                "a ticketless session runs Claude Code on the SDK runtime, which is off for work sessions on this machine"))
        }
        guard let repo = raw?.trimmingCharacters(in: .whitespaces), !repo.isEmpty else {
            return .failure(CheckFailure(check: "request", message: "a ticketless work run needs a repo (owner/repo)"))
        }
        let parts = repo.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts.allSatisfy(isSlugPart) else {
            return .failure(CheckFailure(check: "request", message: "repo must be owner/repo, not \(clip(repo))"))
        }
        var only = config
        only.workspaces = config.workspaces.filter { $0.name == workspace }
        guard only.workspace(forRepoSlug: repo) != nil else {
            return .failure(CheckFailure(check: "repo", message:
                "\(clip(repo)) isn't tracked by workspace \(clip(workspace)) on this machine"))
        }
        guard context.placement.hasClone(workspace, repo) else {
            return .failure(CheckFailure(check: "repo", message:
                "\(clip(repo)) isn't cloned in workspace \(clip(workspace))'s folder on this machine"))
        }
        return .success(repo)
    }

    /// One `/`-separated part of a repo slug: letters, digits, `.`, `_`, `-`,
    /// and not `.` or `..`.
    static func isSlugPart(_ part: String) -> Bool {
        guard !part.isEmpty, part != ".", part != ".." else { return false }
        return part.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    /// Why a run's URL can't be opened here.
    struct URLProblem: Error, Equatable {
        let message: String
    }

    /// `raw` parsed, rebuilt from its parts, and tracked by `workspace`
    /// itself, not just by some workspace (ADR 0019 3g, the rule MCP spawns
    /// follow). And `workspace` must be the one the session will open in.
    static func trackedURL(
        _ raw: String, kind: MCPSpawnURL.Kind, workspace: String, config: AppConfig
    ) -> Result<String, URLProblem> {
        let url: MCPSpawnURL
        do {
            url = try MCPSpawnURL.parse(raw, expecting: kind)
        } catch let refusal as MCPSpawnURL.Refusal {
            return .failure(URLProblem(message: refusal.message))
        } catch {
            return .failure(URLProblem(message: "url isn't one Crow can open"))
        }
        let what = url.provider == .jira ? "Jira project \(url.repo)" : url.repo
        var only = config
        only.workspaces = config.workspaces.filter { $0.name == workspace }
        guard url.trackingWorkspace(in: only) != nil else {
            return .failure(URLProblem(message:
                "\(what) on \(url.host) isn't tracked by workspace \(clip(workspace)) on this machine"))
        }
        // `work-on-issue` and `start-review` take no workspace: the session
        // finds its own again from the URL, the way the review gateway and
        // work placement do. For a repo that is `workspace(forRepoSlug:)`
        // (a workspace naming it exactly beats a glob, then config order);
        // for a Jira issue, the first workspace tracking its project. If that
        // isn't the run's workspace, a run approved for one workspace (and
        // its org's gateway) would open in another, so it is refused. The
        // other workspace isn't named: the reason goes back to the run's org.
        let owner = url.provider == .jira
            ? url.trackingWorkspace(in: config) : config.workspace(forRepoSlug: url.repo)
        guard owner?.name == workspace else {
            return .failure(URLProblem(message:
                "\(what) on \(url.host) opens in another workspace on this machine (one that names it exactly, "
                    + "or comes earlier in the config), not in \(clip(workspace))"))
        }
        return .success(url.canonical)
    }

    /// A name from the run, cut short and quoted for a reason line.
    static func clip(_ s: String) -> String {
        let clean = String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        return "\"" + String(clean.prefix(60)) + "\""
    }
}
