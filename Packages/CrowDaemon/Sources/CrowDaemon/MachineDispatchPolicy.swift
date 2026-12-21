import CrowCore
import CrowIPC
import Foundation

/// What a `crow-session` run asks this machine to start, once every local
/// check passed (crow#1824).
struct DispatchPlan: Sendable, Equatable {
    var mode: MachineDispatchMode
    var workspace: String
    /// The issue or pull request URL, rebuilt from its validated parts.
    var url: String?
    /// A manager run's prompt.
    var prompt: String?
    /// The agent a manager run named. Work and review runs use this
    /// machine's configured agent.
    var agent: String?
    /// The merge mode to set on a work session once it exists (crow#1817).
    var autonomy: SessionAutonomy?
    /// Whether the operator must approve it in the Inbox first.
    var needsApproval: Bool

    /// The RPC that starts it, in its guarded mode.
    var rpc: String {
        switch mode {
        case .work, .explore: return "work-on-issue"
        case .review: return "start-review"
        case .manager: return "create-manager"
        }
    }

    /// Whether the session's id comes back from the RPC. `work-on-issue`
    /// returns before the session exists, so crowd watches for it.
    var sessionIDFromRPC: Bool { mode == .review || mode == .manager }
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
}

/// The facts a decision reads, gathered fresh for each poll.
struct DispatchPolicyContext: Sendable {
    var machineID: String
    var settings: MachineDispatchSettings
    /// The Corveil user the destination's key belongs to (`whoami`). Nil
    /// when it couldn't be read: every run is then refused as not the owner's.
    var userID: String?
    /// The workspaces the destination this run was listed from serves: one
    /// org's gateway and key (ADR 0020). A run may only start a session in
    /// one of these, so a run queued in one org never starts a session on
    /// another org's gateway. Required, so no caller can leave it out.
    var destinationWorkspaces: [String]
    var config: AppConfig
    /// The agent kinds installed here.
    var installedAgents: [String]
    /// Dispatched sessions this machine started in the last hour, plus those
    /// claimed and still starting (``DispatchLedger/budgetCount(since:)``).
    var startsLastHour: Int
}

/// The local checks every run passes before crowd claims it (crow#1824),
/// whatever Corveil already checked: Corveil's caps filter only lists runs,
/// and a bug there must still meet this machine's own allowlist.
enum MachineDispatchPolicy {
    /// The source Corveil stamps on the owner's own `POST /api/crow/dispatch`.
    static let interactiveSource = "interactive"

    static func decide(_ run: CrowSessionRun, context: DispatchPolicyContext) -> DispatchDecision {
        guard run.kind == CrowSessionRun.kind, run.status == "queued", run.attempts == 0 else { return .skip }
        if let host = run.pinnedHost, host.lowercased() != context.machineID.lowercased() { return .skip }
        guard run.hasInput else { return .refuse(check: "request", reason: "the run carries no request") }
        let settings = context.settings

        // The owner's own request, and nobody else's: Corveil stamps
        // `requested_by` from the credential that queued it.
        guard let requester = run.requestedBy?.lowercased(), let user = context.userID?.lowercased(),
              requester == user else {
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

        if let agent = run.agent {
            guard context.installedAgents.contains(agent) else {
                return .refuse(check: "agent", reason: "agent \(clip(agent)) isn't installed on this machine")
            }
            guard settings.agents.isEmpty || settings.agents.contains(agent) else {
                return .refuse(check: "agent", reason: "this machine doesn't take dispatched sessions for agent \(clip(agent))")
            }
            if mode == .manager {
                plan.agent = agent
            } else {
                // `work-on-issue` and `start-review` start the agent the
                // machine is configured for; a run can't pick another.
                let configured = context.config.agentKind(for: mode == .review ? .review : .work).rawValue
                guard agent == configured else {
                    return .refuse(check: "agent", reason:
                        "this machine starts \(mode.rawValue) sessions with \(configured); only a manager run can name its agent")
                }
            }
        }

        switch mode {
        case .work, .explore:
            if run.prompt != nil {
                return .refuse(check: "ticketless", reason:
                    "a \(mode.rawValue) run with a prompt and no issue needs ticketless sessions (crow#1823), "
                        + "which this build of Crow doesn't have; send an issue URL")
            }
            guard let raw = run.ticketURL, run.prURL == nil else {
                return .refuse(check: "request", reason: "a \(mode.rawValue) run needs a ticket_url")
            }
            switch trackedURL(raw, kind: .issue, workspace: workspace, config: context.config) {
            case .success(let url): plan.url = url
            case .failure(let refusal): return .refuse(check: "url", reason: refusal.message)
            }
            if let word = run.autonomyMode { plan.autonomy = SessionAutonomy(argument: word) }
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
        // when approved, not refused here.
        if !plan.needsApproval, context.startsLastHour >= settings.perHour {
            return .refuse(check: "hourly-budget", reason:
                "this machine started or is starting \(context.startsLastHour) dispatched sessions in the last hour "
                    + "(its limit is \(settings.perHour))")
        }
        return plan.needsApproval ? .approve(plan) : .start(plan)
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
