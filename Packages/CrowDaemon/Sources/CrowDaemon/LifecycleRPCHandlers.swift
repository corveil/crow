import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// Session lifecycle verbs (`create-manager`, `mark-in-review`, …) and `job-*`.
///
/// Extracted from `makeCommandRouter`'s dictionary literal (CROW-1134).
func makeLifecycleHandlers(
    appState: AppState,
    store: JSONStore,
    sessionService: SessionService?,
    jobScheduler: JobScheduler?,
    sharedJobs: SharedJobsService? = nil,
    tracker: IssueTracker?,
    devRoot: String,
    sdkHost: @escaping @Sendable () async -> AgentRuntimeStatus? = { nil }
) -> [String: CommandRouter.Handler] {
    // `create-manager`'s body, shared by the local verb and its MCP mode.
    //
    // Spawning a Manager forwards to the app when it's running (its
    // SessionService is the source of truth), and runs on the daemon's own
    // SessionService when the app is down — spawning a real tmux window +
    // agent on the shared cockpit (ADR 0007; CROW-581, M-E2). Without tmux
    // (sessionService == nil) it errors, as before.
    //
    // `caller` is the session that asked (crow#1820), recorded as the new
    // Manager's parent: `from_session` from the CLI, the stdio caller's
    // session over MCP. It never picks the workspace tag in MCP mode.
    let createManager: @Sendable ([String: JSONValue], UUID?) async throws -> [String: JSONValue] = { params, caller in
        guard let sessionService else {
            throw DaemonRPCError.applicationError(
                "Creating a manager requires tmux on the daemon host")
        }
        // `--name` / `--prompt` (CROW-1474). Validated here as well as in
        // the CLI, so the web RPC and scripts get the same rules.
        let requestedName: String?
        let prompt: String?
        do {
            requestedName = try ManagerCreation.validatedName(optionalString(params, "name"))
            prompt = try ManagerCreation.validatedPrompt(optionalString(params, "prompt"))
        } catch let error as ManagerCreation.InvalidRequest {
            throw DaemonRPCError.invalidParams(error.description)
        }
        let requestedAgentKind = params["agent_kind"]?.stringValue
            .flatMap { $0.isEmpty ? nil : AgentKind(rawValue: $0) }
        // `terminal` or `sdk` (crow#1634). Absent: `sdkRuntime.byKind.manager`.
        let requestedRuntime: AgentRuntime?
        switch params["runtime"] {
        case nil, .null?: requestedRuntime = nil
        case let value?:
            guard let raw = value.stringValue, let runtime = AgentRuntime(rawValue: raw) else {
                throw DaemonRPCError.invalidParams("runtime must be terminal or sdk")
            }
            requestedRuntime = runtime
        }
        // Model, effort and permission mode (crow#1988).
        let choice = try agentStartChoice(params)
        // Files attached in New. `EngineMCPGuard` passes none on from MCP.
        let attached = try startAttachments(params, origin: nil)
        // Workspace tag (CROW-1382). Every new extra Manager has one
        // (CROW-1386): explicit `workspace`, else the tagged Manager the
        // request came from (`from_session`), else
        // `defaults.managerWorkspace` — and if none resolves, this throws
        // rather than creating an untagged Manager. This verb only ever
        // creates an *extra* Manager; the primary is never tagged.
        let requestedWorkspace = try optionalString(params, "workspace")
        var context: String?
        if let raw = try optionalString(params, "from_session"), let id = UUID(uuidString: raw) {
            context = await MainActor.run {
                appState.sessions.first { $0.id == id }?.managerWorkspaceTag?.uuidString
            }
        }
        let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
        let tag = try await mapRPCError {
            try ManagerWorkspaceTag.resolve(requested: requestedWorkspace, context: context, config: config)
        }
        // Whether this host can start a Codex Manager on the SDK (crow#1875),
        // asked before the Manager is created, as `new-session` asks. With no
        // `runtime`, the Manager default decides, and where it wants the SDK
        // for Codex it waits for crowd's first host check rather than read
        // "not checked yet" as "can't start".
        let host: AgentRuntimeStatus?
        switch requestedRuntime {
        case .sdk?: host = await sdkHost()
        case .terminal?: host = nil
        case nil:
            let agentKind = await MainActor.run {
                AgentRegistry.shared.registeredKind(requestedAgentKind) ?? appState.agentKind(for: .manager)
            }
            host = await sessionService.sdkHostForNewManager(agentKind: agentKind)
        }
        let created = try await MainActor.run { () throws -> (id: UUID, name: String, sdk: Bool) in
            // An explicit `sdk` the Manager can't run on is refused before
            // anything is created, as `new-session` refuses it (crow#1634).
            if requestedRuntime != nil || choice.setsRuntimeOptions {
                let agentKind = AgentRegistry.shared.registeredKind(requestedAgentKind)
                    ?? appState.agentKind(for: .manager)
                do {
                    let runtime = try config.sdkRuntime.newSessionRuntime(
                        requested: requestedRuntime, kind: .manager, agent: agentKind, host: host)
                    try choice.check(
                        agent: agentKind, runtime: runtime,
                        withoutAsking: config.sdkRuntime.runsWithoutAsking(agent: agentKind, kind: .manager))
                } catch {
                    throw DaemonRPCError.applicationError(error.localizedDescription)
                }
            }
            // Named at creation, never renamed afterwards: a follow-up
            // `renameSession` would paste `/rename` into the pane before
            // the agent owns stdin and offset the seeded brief (CROW-1237).
            let name = requestedName ?? ManagerCreation.defaultName(
                existing: Set(appState.managerSessions.map(\.name)))
            // The prompt goes the `todo explore` way: written to the
            // explore brief file and passed as argv on first launch,
            // never pasted (CROW-1327).
            // Attached files are the Manager's own before it launches, and
            // its brief lists them.
            let sessionID = UUID()
            let brief = StartAttachments.prompt(
                prompt, listing: StartAttachments.adopt(attached, into: sessionID))
            let id = sessionService.createManagerSession(
                name: name, cwd: devRoot, agentKind: requestedAgentKind,
                initialPrompt: brief, workspaceID: tag.workspaceID, runtime: requestedRuntime,
                sessionID: sessionID,
                parentSessionID: SessionLineage.parent(of: caller, sessions: appState.sessions),
                sdkHost: host, choice: choice)
            return (id, name, sessionService.isSDKManager(id))
        }
        let id = created.id
        let briefed = prompt != nil || !attached.isEmpty
        // An SDK Manager's brief is its first message: `seeded` is whether
        // the runner acknowledged it (receipt `seed:<session>`), not whether
        // a pane came up.
        let launch = created.sdk ? await sessionService.awaitManagerLaunch(sessionID: id) : nil
        return await MainActor.run {
            let path = TodoRPC.explorePromptPath(sessionID: id)
            let onSDK = sessionService.isSDKManager(id)
            let seeded: Bool
            if onSDK {
                if case .running(seeded: true)? = launch { seeded = briefed } else { seeded = false }
            } else {
                seeded = ManagerCreation.seeded(
                    promptGiven: briefed,
                    briefWritten: FileManager.default.fileExists(atPath: path),
                    paneUp: appState.terminals[id]?.first != nil)
            }
            var result: [String: JSONValue] = [
                "session_id": .string(id.uuidString),
                "name": .string(created.name),
                "workspace_id": .string(tag.workspaceID.uuidString),
                "workspace_name": .string(tag.workspaceName),
                "agent_runtime": .string(onSDK ? AgentRuntime.sdk.rawValue : AgentRuntime.terminal.rawValue),
                "seeded": .bool(seeded),
            ]
            if briefed, !seeded {
                result["warning"] = .string(onSDK
                    ? ManagerSDKLaunchOutcome.unseededWarning(launch, sessionID: id)
                    : "The Manager launched without its prompt (\(path) was not written or the pane never appeared). "
                        + "Once it is ready, `crow send` it a line such as \"Read and follow the instructions in <file>\" "
                        + "(`crow list-terminals --session \(id.uuidString)` gives the terminal).")
            }
            return result
        }
    }
    // The Manager sessions a job's `manager` param may name (CROW-1606).
    let managerSessionIDs: @Sendable () async -> Set<UUID> = {
        await MainActor.run { Set(appState.managerSessions.map(\.id)) }
    }
    // The explicit annotation is load-bearing, not decoration: a large
    // dictionary of closures without a contextual type blows Swift's
    // type-checker solver budget (CROW-1134).
    let handlers: [String: CommandRouter.Handler] = [
        "create-manager": { params in
            // MCP `create_manager` (CROW-1563): a required, marked prompt and
            // never `from_session`, rate limited and audited. See
            // `EngineMCPGuard.createManager`.
            let origin = try daemonMCPOrigin(params)
            let caller = EngineMCPGuard.lineageCaller(origin: origin, params: params)
            if let origin {
                _ = try startAttachments(params, origin: origin)  // refuses any
                return try await EngineMCPGuard.createManager(
                    origin: origin, params: params, limiter: .shared,
                    create: { try await createManager($0, caller) })
            }
            return try await createManager(params, caller)
        },
        // Session-lifecycle verbs, shared by the web session menu and the `crow`
        // CLI (CROW-816).
        //
        // Deliberately NOT gated on the session's *current* status: the UI's
        // active/inReview/completed conditions decide which menu items to draw,
        // not what's legal. Enforcing them would break idempotent scripting
        // (running `crow complete-session` twice must not fail).
        //
        // Moves the provider's board to In Review *and* flips the Crow session
        // (#876). Board first: a failed board move must not leave a success
        // receipt behind, exactly as `mark-issue-done` orders it. Runs on the
        // daemon's own IssueTracker — a pure provider CLI call, fully headless.
        "mark-in-review": { params in
            // The session id is resolved after the tracker guard, so a
            // provider-less daemon names the missing capability first.
            @Sendable func markInReview(_ resolveID: () throws -> UUID) async throws -> [String: JSONValue] {
                // Tracker guard first, matching `mark-issue-done`: a provider-less
                // daemon reports the missing capability rather than quietly
                // degrading to a status-only write — which is the exact half-action
                // this verb spent the post-ADR-0010 window performing.
                guard let tracker else {
                    throw DaemonRPCError.applicationError(
                        "Marking a session in review requires a provider-configured daemon")
                }
                let id = try resolveID()
                // Preconditions (session, Manager, ticket, provider) and every
                // provider failure surface as typed `SessionActionError`s — the
                // tracker is the single source of truth for them, so there is
                // nothing to re-check here. A non-nil return is additive: the
                // board could not move, but the session transition below can.
                let warning = try await tracker.markInReview(sessionID: id)
                // The tracker moves the session via `onSetSessionInReview`,
                // which is only wired when the daemon has a SessionService
                // (`wireTerminalAutomations`) — on a no-tmux host it is nil, so
                // a transitioned board would leave the session active while we
                // returned a success receipt. Apply the transition here too:
                // idempotent when the callback already fired, and it reuses the
                // same SessionService-or-direct-write fallback as
                // `complete-session`.
                _ = try await MainActor.run {
                    try applySessionStatus(
                        id: id, to: .inReview,
                        appState: appState, store: store, sessionService: sessionService)
                }
                return SessionLifecycleRPC.statusResult(id: id, status: .inReview, warning: warning)
            }
            // MCP `set_session_status` with `move_ticket` (CROW-1564): the same
            // move, behind the ADR 0019 CROW-1561 guards, which run before the
            // provider is called. See `EngineMCPGuard.setSessionStatus`.
            let origin: MCPWriteOrigin?
            do { origin = try MCPWriteOrigin.from(params: params) } catch {
                throw DaemonRPCError.invalidParams(error.localizedDescription)
            }
            return try await mapRPCError {
                if let origin {
                    return try await EngineMCPGuard.setSessionStatus(
                        origin: origin, rpc: "mark-in-review", params: params, appState: appState,
                        apply: { id, _ in try await markInReview { id } })
                }
                return try await markInReview { try SessionLifecycleRPC.sessionID(from: params) }
            }
        },
        // Provider ticket transition (close / project-board move) run on the
        // daemon's own IssueTracker — a pure provider CLI call (gh/glab/Jira/
        // Corveil), no terminal needed, fully headless (CROW-581, M-E).
        "mark-issue-done": { params in
            // Tracker guard stays first: `LocalLiveActionTests` pins that a
            // provider-less daemon reports the missing capability before it
            // bothers validating params.
            guard let tracker else {
                throw DaemonRPCError.applicationError("Marking the issue done requires a provider-configured daemon")
            }
            return try await mapRPCError {
                let id = try SessionLifecycleRPC.sessionID(from: params)
                // Preconditions and provider failures both surface as typed
                // `SessionActionError`s — the tracker is the single source of
                // truth for them, so there's nothing to re-check here.
                try await tracker.markIssueDone(sessionID: id)
                // The tracker completes the session via `onCompleteSession`,
                // which is only wired when the daemon has a SessionService
                // (`wireTerminalAutomations`) — on a no-tmux host it is nil, so
                // a closed issue would leave the session active while we
                // returned a success receipt. Apply the transition here too:
                // idempotent when the callback already fired, and it reuses the
                // same SessionService-or-direct-write fallback as
                // `complete-session`.
                _ = try await MainActor.run {
                    try applySessionStatus(
                        id: id, to: .completed,
                        appState: appState, store: store, sessionService: sessionService)
                }
                return SessionLifecycleRPC.okResult(id: id)
            }
        },
        "complete-session": { params in
            return try await mapRPCError {
                let id = try SessionLifecycleRPC.sessionID(from: params)
                return try await MainActor.run {
                    try applySessionStatus(
                        id: id, to: .completed,
                        appState: appState, store: store, sessionService: sessionService)
                }
            }
        },
        "set-session-active": { params in
            return try await mapRPCError {
                let id = try SessionLifecycleRPC.sessionID(from: params)
                return try await MainActor.run {
                    try applySessionStatus(
                        id: id, to: .active,
                        appState: appState, store: store, sessionService: sessionService)
                }
            }
        },
        // Set the session's PR to Ship by adding `crow:merge` to it (crow#1977),
        // on the daemon's own IssueTracker, fully headless (CROW-581, M-E). The
        // session's own agent can't: `from_session` is `$CROW_SESSION_ID`.
        "add-merge-label": { params in
            guard let tracker else {
                throw DaemonRPCError.applicationError("Adding the merge label requires a provider-configured daemon")
            }
            return try await mapRPCError {
                let id = try SessionLifecycleRPC.sessionID(from: params)
                // The label really did land (a failure throws above), so `ok`
                // stays true — but a label the watcher will never act on is
                // exactly #888's silent failure, hence the additive warning.
                let warning = try await tracker.addMergeLabel(
                    sessionID: id, caller: SessionLineage.callerID(params["from_session"]?.stringValue))
                return SessionLifecycleRPC.okResult(id: id, warning: warning)
            }
        },
        // Clear the auto-merge watcher's latches on the session's PR and
        // re-evaluate it now, once a human fixed what blocked it (CROW-1793).
        // Its MCP mode (`retry_auto_merge`, sessions:status) runs the ADR 0019
        // CROW-1561 guards first. See `EngineMCPGuard.retryAutoMerge`.
        "retry-auto-merge": { params in
            guard let tracker else {
                throw DaemonRPCError.applicationError("Retrying auto-merge requires a provider-configured daemon")
            }
            let origin: MCPWriteOrigin?
            do { origin = try MCPWriteOrigin.from(params: params) } catch {
                throw DaemonRPCError.invalidParams(error.localizedDescription)
            }
            @Sendable func retry(_ id: UUID) async throws -> [String: JSONValue] {
                try await tracker.retryAutoMerge(sessionID: id).json
            }
            return try await mapRPCError {
                if let origin {
                    return try await EngineMCPGuard.retryAutoMerge(
                        origin: origin, params: params, appState: appState, apply: retry)
                }
                return try await retry(try SessionLifecycleRPC.sessionID(from: params))
            }
        },

        // Run a scheduled job on demand. Forwarded to the app when it's running (its
        // JobScheduler is the source of truth then); with the app down the daemon
        // runs it on its OWN JobScheduler — spawning the worktree/session/agent
        // headlessly. Needs tmux (a SessionService-backed scheduler); without one
        // it errors, as before (ADR 0007; CROW-581, M-E2).
        "run-job": { params in
            guard let jobScheduler else {
                throw DaemonRPCError.applicationError("Running a job requires tmux on the daemon host")
            }
            guard let idStr = params["job_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw DaemonRPCError.invalidParams("job_id required")
            }
            await MainActor.run { jobScheduler.runNow(id) }
            return ["ok": .bool(true)]
        },

        // Job management for `crow job` (CROW-604). Mutating verbs change
        // `AppConfig.jobs` under the shared config lock — the same source the
        // scheduler's `jobsProvider` and the web Settings UI read. Write verbs
        // are local-direct on `/rpc` (see `RPCWebSocketHandler.localOnlyDenial`).
        "job-list": { _ in
            let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
            // Shared jobs follow the local ones (CROW-1607). With no shared repo
            // configured the list is exactly the local jobs, as before.
            let shared = await sharedJobsJSON(sharedJobs)
            return ["jobs": .array(config.jobs.map { JobRPC.jobJSON($0) } + shared)]
        },
        "job-get": { params in
            let id = try jobIDParam(params)
            let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
            if let job = config.jobs.first(where: { $0.id == id }) {
                return ["job": JobRPC.jobJSON(job)]
            }
            if let shared = await sharedJobJSON(sharedJobs, id: id) {
                return ["job": shared]
            }
            throw DaemonRPCError.applicationError("Job not found")
        },
        "job-add": { params in
            try await mapRPCError {
                let name = try JobRPC.decodeName(params["name"])
                // `manager` (CROW-1606) replaces `workspace` + `repo`: the job
                // runs in a Manager and has no repo.
                let managerRef = params["manager"]?.stringValue
                let repo: String
                if managerRef != nil {
                    guard params["repo"] == nil, params["workspace"] == nil else {
                        throw RPCError.invalidParams(
                            "manager can't be combined with workspace or repo: a Manager job has no repo, and --manager names the workspace itself")
                    }
                    repo = ""
                } else {
                    guard params["workspace"]?.stringValue != nil else {
                        throw RPCError.invalidParams("workspace required (or manager)")
                    }
                    repo = try JobRPC.validateRepoSlug(params["repo"]?.stringValue ?? "")
                }
                guard let scheduleValue = params["schedule"] else {
                    throw RPCError.invalidParams("schedule required")
                }
                let schedule = try JobRPC.decodeSchedule(scheduleValue)
                let prompts = try JobRPC.decodePrompts(params["prompts"])
                let enabled = params["enabled"]?.boolValue ?? true
                let timeZone = try JobRPC.decodeTimeZone(params["time_zone"])
                // `terminal`, `sdk` or `default` (crow#1633). Absent: the default.
                let agentRuntime = try JobRPC.decodeAgentRuntime(params["agent_runtime"]) ?? nil
                if managerRef != nil, agentRuntime == .sdk {
                    throw RPCError.invalidParams(JobRPC.managerSDKRefusal)
                }
                let sharedNames = await sharedJobNames(sharedJobs)

                if params["shared"]?.boolValue == true {
                    // A shared job is published to the shared repo, never
                    // written to config.json (ADR 0036).
                    guard let sharedJobs, await sharedJobs.settings != nil else {
                        throw SharedJobStoreError.notConfigured
                    }
                    let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
                    let workspace: String
                    let target: JobTarget
                    if let managerRef {
                        // A shared job runs on whichever machine claims its
                        // period: a fresh Manager there (#1709), never an
                        // existing Manager, which is one machine's (CROW-1606).
                        (target, workspace) = try JobRPC.resolveManagerTarget(
                            managerRef, managerSessionIDs: await managerSessionIDs(), config: config)
                        guard target.canBeShared else { throw RPCError.invalidParams(sharedManagerJobRefusal) }
                    } else {
                        workspace = params["workspace"]?.stringValue ?? ""
                        try validateJobWorkspace(workspace, config: config)
                        target = .repo
                    }
                    let localNames = config.jobs.map(\.name)
                    let job = JobConfig(
                        name: name, workspace: workspace, repo: repo,
                        prompts: prompts, schedule: schedule, enabled: enabled, target: target,
                        shared: true, timeZone: timeZone ?? TimeZone.current.identifier,
                        agentRuntime: agentRuntime)
                    try await sharedJobs.update { jobs in
                        if let error = JobConfig.validateName(name, existingNames: jobs.map(\.name) + localNames) {
                            throw RPCError.invalidParams(error)
                        }
                        return jobs + [job]
                    }
                    guard let json = await sharedJobJSON(sharedJobs, id: job.id) else {
                        throw RPCError.applicationError("Job not found")
                    }
                    return ["job": json]
                }

                let managerIDs = await managerSessionIDs()
                let job = try mutateConfig(devRoot: devRoot) { config -> JobConfig in
                    let workspace: String
                    let target: JobTarget
                    if let managerRef {
                        (target, workspace) = try JobRPC.resolveManagerTarget(
                            managerRef, managerSessionIDs: managerIDs, config: config)
                    } else {
                        workspace = params["workspace"]?.stringValue ?? ""
                        try validateJobWorkspace(workspace, config: config)
                        target = .repo
                    }
                    if let error = JobConfig.validateName(name, existingNames: config.jobs.map(\.name) + sharedNames) {
                        throw RPCError.invalidParams(error)
                    }
                    let job = JobConfig(
                        name: name, workspace: workspace, repo: repo,
                        prompts: prompts, schedule: schedule, enabled: enabled, target: target,
                        timeZone: timeZone, agentRuntime: agentRuntime)
                    config.jobs.append(job)
                    return job
                }
                return ["job": JobRPC.jobJSON(job)]
            }
        },
        "job-edit": { params in
            try await mapRPCError {
                let id = try jobIDParam(params)
                let newSchedule = try params["schedule"].map { try JobRPC.decodeSchedule($0) }
                let newPrompts = try params["prompts"].map { try JobRPC.decodePrompts($0) }
                let managerRef = params["manager"]?.stringValue
                if managerRef != nil, params["repo"] != nil || params["workspace"] != nil {
                    throw RPCError.invalidParams(
                        "manager can't be combined with workspace or repo: pass manager to make it a Manager job, or repo (and workspace) to make it a repo job")
                }
                let newTimeZone = try JobRPC.decodeTimeZone(params["time_zone"])
                let edits = JobEdits(
                    params: params, schedule: newSchedule, prompts: newPrompts, timeZone: newTimeZone,
                    agentRuntime: try JobRPC.decodeAgentRuntime(params["agent_runtime"]),
                    managerSessionIDs: managerRef == nil ? [] : await managerSessionIDs())

                if let sharedJobs, await isSharedJob(sharedJobs, id: id) {
                    let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
                    return try await editSharedJob(sharedJobs, id: id) { job, jobs in
                        let otherNames = jobs.filter { $0.id != id }.map(\.name) + config.jobs.map(\.name)
                        try edits.apply(to: &job, otherNames: otherNames, config: config)
                    }
                }

                let sharedNames = await sharedJobNames(sharedJobs)
                let job = try mutateConfig(devRoot: devRoot) { config -> JobConfig in
                    guard let idx = config.jobs.firstIndex(where: { $0.id == id }) else {
                        throw RPCError.applicationError("Job not found")
                    }
                    var job = config.jobs[idx]
                    let otherNames = config.jobs.filter { $0.id != id }.map(\.name) + sharedNames
                    try edits.apply(to: &job, otherNames: otherNames, config: config)
                    config.jobs[idx] = job
                    return job
                }
                return ["job": JobRPC.jobJSON(job)]
            }
        },
        "job-enable": { params in
            try await mapRPCError {
                let id = try jobIDParam(params)
                if let sharedJobs, await isSharedJob(sharedJobs, id: id) {
                    return try await editSharedJob(sharedJobs, id: id) { job, _ in job.enabled = true }
                }
                let job = try mutateConfig(devRoot: devRoot) { config -> JobConfig in
                    guard let idx = config.jobs.firstIndex(where: { $0.id == id }) else {
                        throw RPCError.applicationError("Job not found")
                    }
                    config.jobs[idx].enabled = true
                    return config.jobs[idx]
                }
                return ["job": JobRPC.jobJSON(job)]
            }
        },
        "job-disable": { params in
            try await mapRPCError {
                let id = try jobIDParam(params)
                if let sharedJobs, await isSharedJob(sharedJobs, id: id) {
                    return try await editSharedJob(sharedJobs, id: id) { job, _ in job.enabled = false }
                }
                let job = try mutateConfig(devRoot: devRoot) { config -> JobConfig in
                    guard let idx = config.jobs.firstIndex(where: { $0.id == id }) else {
                        throw RPCError.applicationError("Job not found")
                    }
                    config.jobs[idx].enabled = false
                    return config.jobs[idx]
                }
                return ["job": JobRPC.jobJSON(job)]
            }
        },
        "job-delete": { params in
            try await mapRPCError {
                let id = try jobIDParam(params)
                if let sharedJobs, await isSharedJob(sharedJobs, id: id) {
                    // Deleting a shared job deletes it for every machine.
                    try await sharedJobs.update { jobs in
                        guard jobs.contains(where: { $0.id == id }) else {
                            throw RPCError.applicationError("Job not found")
                        }
                        return jobs.filter { $0.id != id }
                    }
                    return ["deleted": .bool(true), "job_id": .string(id.uuidString)]
                }
                try mutateConfig(devRoot: devRoot) { config in
                    guard config.jobs.contains(where: { $0.id == id }) else {
                        throw RPCError.applicationError("Job not found")
                    }
                    config.jobs.removeAll { $0.id == id }
                }
                return ["deleted": .bool(true), "job_id": .string(id.uuidString)]
            }
        },
        "job-duplicate": { params in
            try await mapRPCError {
                let id = try jobIDParam(params)
                let sharedNames = await sharedJobNames(sharedJobs)
                if let sharedJobs, await isSharedJob(sharedJobs, id: id) {
                    // A shared job's copy is shared too, and disabled.
                    let localNames = (ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()).jobs.map(\.name)
                    let copyID = UUIDBox()
                    let published = try await sharedJobs.update { jobs in
                        guard let original = jobs.first(where: { $0.id == id }) else {
                            throw RPCError.applicationError("Job not found")
                        }
                        let copy = original.duplicated(existingNames: jobs.map(\.name) + localNames)
                        copyID.set(copy.id)
                        return jobs + [copy]
                    }
                    guard let copy = published.first(where: { $0.id == copyID.value }),
                          let json = await sharedJobJSON(sharedJobs, id: copy.id) else {
                        throw RPCError.applicationError("Job not found")
                    }
                    return ["job": json]
                }
                let copy = try mutateConfig(devRoot: devRoot) { config -> JobConfig in
                    guard let original = config.jobs.first(where: { $0.id == id }) else {
                        throw RPCError.applicationError("Job not found")
                    }
                    let copy = original.duplicated(existingNames: config.jobs.map(\.name) + sharedNames)
                    config.jobs.append(copy)
                    return copy
                }
                return ["job": JobRPC.jobJSON(copy)]
            }
        },
        "job-run": { params in
            let id = try jobIDParam(params)
            let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
            let shared = await isSharedJob(sharedJobs, id: id)
            guard config.jobs.contains(where: { $0.id == id }) || shared else {
                throw DaemonRPCError.applicationError("Job not found")
            }
            guard let jobScheduler else {
                throw DaemonRPCError.applicationError("Running a job requires tmux on the daemon host")
            }
            do {
                let result = try await jobScheduler.runNowReporting(id)
                // An SDK run (crow#1633) has no agent terminal: `terminal_id`
                // is null, and the session opens in the SDK view.
                return [
                    "job_id": .string(id.uuidString),
                    "session_id": .string(result.sessionID.uuidString),
                    "terminal_id": result.terminalID.map { .string($0.uuidString) } ?? .null,
                    "agent_runtime": .string(result.runtime.rawValue),
                ]
            } catch let error as JobScheduler.RunNowError {
                throw DaemonRPCError.applicationError(error.localizedDescription)
            }
        },
    ]
    return handlers
}

/// Parse the `job_id` param shared by every id-taking `job-*` method.
private func jobIDParam(_ params: [String: JSONValue]) throws -> UUID {
    guard let idStr = params["job_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
        throw DaemonRPCError.invalidParams("job_id required (UUID)")
    }
    return id
}

private func validateJobWorkspace(_ workspace: String, config: AppConfig) throws {
    guard config.workspaces.contains(where: { $0.name == workspace }) else {
        throw RPCError.invalidParams("Unknown workspace '\(workspace)'")
    }
}

/// The field changes one `job-edit` asks for, applied the same way to a local
/// job (under the config lock) and a shared one (inside the store's
/// compare-and-swap retry, so it must be repeatable).
private struct JobEdits: Sendable {
    let params: [String: JSONValue]
    let schedule: JobSchedule?
    let prompts: [String]?
    let timeZone: String?
    /// `agent_runtime` (crow#1633): nil leaves it, `.some(nil)` sets the
    /// default.
    let agentRuntime: AgentRuntime??
    /// The Manager sessions `manager` may name (CROW-1606); read only when
    /// the edit passes `manager`.
    let managerSessionIDs: Set<UUID>

    func apply(to job: inout JobConfig, otherNames: [String], config: AppConfig) throws {
        if params["name"] != nil {
            let name = try JobRPC.decodeName(params["name"])
            if name != job.name {
                if let error = JobConfig.validateName(name, existingNames: otherNames) {
                    throw RPCError.invalidParams(error)
                }
                job.name = name
            }
        }
        // `manager` retargets the job to a Manager; `repo` makes it a repo job
        // (again); a lone `workspace` moves a repo or fresh-Manager job.
        if let managerRef = params["manager"]?.stringValue {
            let (target, workspace) = try JobRPC.resolveManagerTarget(
                managerRef, managerSessionIDs: managerSessionIDs, config: config)
            // A shared job may open a fresh Manager (#1709), never target an
            // existing one: that Manager is one machine's (CROW-1606).
            guard !job.shared || target.canBeShared else { throw RPCError.invalidParams(sharedManagerJobRefusal) }
            (job.target, job.workspace) = (target, workspace)
            job.repo = ""
            // A Manager job runs on its Manager's runtime (crow#1980): the
            // SDK pinned for its repo runs no longer applies.
            if job.agentRuntime == .sdk { job.agentRuntime = nil }
        } else if let repo = params["repo"]?.stringValue {
            if let workspace = params["workspace"]?.stringValue {
                try validateJobWorkspace(workspace, config: config)
                job.workspace = workspace
            } else if job.target.isManager {
                // A Manager job becoming a repo job again needs a workspace:
                // the one it has (a fresh-Manager job's, or the one its
                // Manager was in at the last run), or one passed with it.
                guard !job.workspace.isEmpty else {
                    throw RPCError.invalidParams("workspace required to make this a repo job")
                }
                try validateJobWorkspace(job.workspace, config: config)
            }
            job.repo = try JobRPC.validateRepoSlug(repo)
            job.target = .repo
        } else if let workspace = params["workspace"]?.stringValue {
            if case .manager = job.target {
                throw RPCError.invalidParams(
                    "This job runs in a Manager session, which has its own workspace. Pass manager to retarget it, or repo to make it a repo job.")
            }
            try validateJobWorkspace(workspace, config: config)
            job.workspace = workspace
        }
        if let prompts { job.prompts = prompts }
        if let schedule { job.schedule = schedule }
        if let timeZone { job.timeZone = timeZone }
        if let agentRuntime { job.agentRuntime = agentRuntime }
        if let refusal = JobRPC.runtimeRefusal(job) { throw RPCError.invalidParams(refusal) }
    }
}

/// Why a shared job can't target an existing Manager (CROW-1606 / CROW-1607).
/// A fresh Manager per run is allowed (#1709); this is the `.manager` refusal.
let sharedManagerJobRefusal =
    "A shared job can't run in a Manager: it runs on whichever machine claims its period, "
    + "and a Manager belongs to one machine. Keep the Manager job local, or share a repo job."

/// Carries the new copy's id out of a `job-duplicate` store update.
private final class UUIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = UUID()
    var value: UUID { lock.withLock { stored } }
    func set(_ id: UUID) { lock.withLock { stored = id } }
}

/// A string param that may be absent or null; any other non-string type is
/// rejected rather than read as "absent".
private func optionalString(_ params: [String: JSONValue], _ key: String) throws -> String? {
    guard let value = params[key], value != .null else { return nil }
    guard let string = value.stringValue else {
        throw DaemonRPCError.invalidParams("\(key) must be a string")
    }
    return string
}
