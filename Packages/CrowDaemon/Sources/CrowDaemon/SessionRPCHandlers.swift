import CrowCore
import CrowEngine
import CrowGit
import CrowIPC
import CrowPersistence
import CrowProvider
import CrowTerminal
import Foundation

/// `before_id` / `after_id` on `reorder-manager`. Missing and JSON null are
/// "not passed". Anything else that isn't a UUID is a param error.
private func optionalUUIDParam(_ params: [String: JSONValue], _ key: String) throws -> UUID? {
    guard let value = params[key] else { return nil }
    if case .null = value { return nil }
    guard let raw = value.stringValue, let id = UUID(uuidString: raw) else {
        throw DaemonRPCError.invalidParams("\(key) must be a UUID")
    }
    return id
}

/// What `new-session` answers, for a session it just created or one an
/// earlier call with the same `request_key` did (crow#1935).
private func newSessionReply(_ session: Session) -> [String: JSONValue] {
    var body: [String: JSONValue] = [
        "session_id": .string(session.id.uuidString),
        "name": .string(session.name),
        "agent_kind": .string(session.agentKind.rawValue),
        "agent_runtime": .string(session.agentRuntime.rawValue),
    ]
    if let setting = session.mergeSetting?.mode {
        body["autonomy"] = .string(setting.rawValue)
        // The setting's contract. crowd gives it to the session's agent
        // itself once the agent is up (`deliverAutonomySeeds`), so a
        // caller needn't pass it on.
        body["seed"] = .string(setting.seed)
    }
    return body
}

/// Open Scratch items keyed by the Manager session they link. A done item is
/// dropped so the header control disappears after "Mark Scratch Done". When
/// several open items point at one session, the newest `updatedAt` wins; ties
/// keep the earlier item.
private func linkedOpenScratchBySession(_ items: [TodoItem]) -> [UUID: TodoItem] {
    var best: [UUID: TodoItem] = [:]
    for item in items where item.state != .done {
        guard let sessionID = item.linkedSessionID else { continue }
        if let current = best[sessionID], current.updatedAt >= item.updatedAt { continue }
        best[sessionID] = item
    }
    return best
}

/// Session CRUD, terminal/agent ops, host GUI launch, and session-local
/// reads (`list-agents`, `list-artifacts`, `get-session-terminal-preview`).
///
/// Extracted from `makeCommandRouter`'s dictionary literal (CROW-1134).
func makeSessionHandlers(
    appState: AppState,
    store: JSONStore,
    git: GitManager,
    devRoot: String,
    cockpit: TerminalCockpit?,
    tracker: IssueTracker?,
    sessionService: SessionService?,
    autoRespond: AutoRespondCoordinator?,
    agentRuntime: (any AgentRuntimeControl)? = nil,
    sdkHost: @escaping @Sendable () async -> AgentRuntimeStatus? = { nil },
    sharedJobs: SharedJobsService? = nil,
    mergeNumbers: MergeNumbersService? = nil,
    awsSignIn: AWSSignInService? = nil,
    releases: ReleaseRPC? = nil
) -> [String: CommandRouter.Handler] {
    // The explicit annotation is load-bearing, not decoration: a large
    // dictionary of closures without a contextual type blows Swift's
    // type-checker solver budget (CROW-1134).
    let handlers: [String: CommandRouter.Handler] = [
        "new-session": { params in
            let name = params["name"]?.stringValue ?? "untitled"
            guard Validation.isValidSessionName(name) else {
                throw DaemonRPCError.invalidParams(
                    "Invalid session name (max \(Validation.maxSessionNameLength) chars, no control characters)")
            }
            // `terminal` or `sdk` (#1622). Absent: the configured default.
            let requestedRuntime: AgentRuntime?
            switch params["runtime"] {
            case nil, .null?: requestedRuntime = nil
            case let value?:
                guard let raw = value.stringValue, let runtime = AgentRuntime(rawValue: raw) else {
                    throw DaemonRPCError.invalidParams("runtime must be terminal or sdk")
                }
                requestedRuntime = runtime
            }
            // The daemon creates only `work` sessions. `manager` sessions need
            // the app's `SessionService` (terminal + agent wiring), which is
            // AppKit-locked and out of scope for M0.
            let kindStr = params["kind"]?.stringValue
            if requestedRuntime == .sdk, let kindStr, let kind = SessionKind(rawValue: kindStr), kind != .work {
                // Managers (crow#1634) and reviews (crow#1635) do run on the
                // SDK, but neither starts from here.
                if kind == .manager {
                    throw DaemonRPCError.invalidParams(
                        "new-session creates work sessions only; start a Manager on the SDK runtime with "
                            + "crow create-manager --runtime sdk.")
                }
                if kind == .review {
                    throw DaemonRPCError.invalidParams(
                        "A review starts on the SDK runtime from its pull request: crow start-review --url <pr-url> --runtime sdk")
                }
                if !SDKRuntimeSettings.supportedKinds.contains(kind) {
                    throw DaemonRPCError.invalidParams(
                        SDKRuntimeSettings.Refusal.unsupportedKind(kind).localizedDescription)
                }
            }
            guard kindStr == nil || kindStr == "work" else {
                throw DaemonRPCError.invalidParams(
                    "Only work sessions are supported by the daemon (manager sessions require the desktop app)")
            }
            let requestedAgentKind = params["agent_kind"]?.stringValue
                .flatMap { $0.isEmpty ? nil : AgentKind(rawValue: $0) }
            let isExplore = params["explore"]?.boolValue == true
            let isCascade = params["cascade"]?.boolValue == true
            guard !(isExplore && isCascade) else {
                throw DaemonRPCError.invalidParams("explore and cascade can't be combined")
            }
            // Model, effort and permission mode (crow#1988): `setup.sh` passes
            // on what New picked. The agent is read above.
            let choice = try agentStartChoice(params)
            // The merge setting at creation (crow#1817, crow#1977). Absent:
            // the default, which `SessionAutonomy.resolve` derives.
            let autonomy = try parseAutonomyParam(params["autonomy"])
            // One per caller's attempt (crow#1935): a repeat with the same key
            // gets the session the first call created.
            let requestKey = try optionalUUIDParam(params, "request_key")
            // Read once, off the main actor, as `list-sessions` does.
            let config = ConfigStore.loadConfig(devRoot: devRoot)
            let sdkRuntime = config?.sdkRuntime ?? SDKRuntimeSettings()
            // The session `crow new-session` ran in (crow#1820): setup.sh's
            // caller is the Manager whose agent ran /crow-workspace.
            let caller = SessionLineage.callerID(params["from_session"]?.stringValue)
            // Registry gate (CROW-593; #834), matching the app's new-session
            // surface: honor the requested kind only if registered, else the
            // configured default — no unregistered kind persists here either.
            let agentKind = await MainActor.run {
                AgentRegistry.shared.registeredKind(requestedAgentKind) ?? appState.agentKind(for: .work)
            }
            // Whether this host can start Codex on the SDK (crow#1872): its
            // runner starts it and its `codex` passes. Asked only when it
            // decides something, from the cached host check.
            let host = sdkRuntime.enabled && SDKRuntimeSettings.needsHostCheck(agent: agentKind)
                ? await sdkHost() : nil
            return try await MainActor.run {
                // Looked up in the same main-actor block that appends, so two
                // calls with one key can't both create. The key alone
                // decides: names aren't unique (crow#1935).
                if let requestKey,
                   let existing = appState.sessions.first(where: { $0.creationKey == requestKey }) {
                    return newSessionReply(existing)
                }
                // Refused before anything is created: an explicit `sdk` the
                // session can't run on never becomes a terminal session.
                let runtime: AgentRuntime
                do {
                    runtime = try sdkRuntime.newSessionRuntime(
                        requested: requestedRuntime, kind: .work, agent: agentKind, host: host)
                    try choice.check(agent: agentKind, runtime: runtime)
                } catch {
                    throw DaemonRPCError.applicationError(error.localizedDescription)
                }
                let parent = SessionLineage.parent(of: caller, sessions: appState.sessions)
                var session = Session(name: name, kind: .work, agentKind: agentKind,
                                      agentRuntime: runtime, isExplore: isExplore, isCascade: isCascade,
                                      mergeSetting: autonomy.map { StoredMergeSetting(mode: $0, source: .set) },
                                      parentSessionID: parent, creationKey: requestKey)
                choice.apply(to: &session)
                let created = session
                appState.sessions.append(created)
                store.mutate { $0.sessions.append(created) }
                return newSessionReply(created)
            }
        },

        // Expanded for the web UI: enough per session to render the sidebar
        // rows and the detail header (status/kind/agent/ticket + primary
        // worktree), plus ticket labels and hook-activity state. Live PR status
        // is not here — it comes from `list-sessions-live`.
        "list-sessions": { _ in
            // One config read per poll, off the main actor: workspace names for
            // tagged extra Managers (CROW-1382) and the debug-mode gate.
            let config = ConfigStore.loadConfig(devRoot: devRoot)
            let workspaceNames: [UUID: String] = Dictionary(
                (config?.workspaces ?? []).map { ($0.id, $0.name) },
                uniquingKeysWith: { first, _ in first })
            // The recording indicator (CROW-1423) is a debug-mode feature: off,
            // there is no context, the ledger isn't read and rows carry no
            // `recording`.
            let recording = await RecordingStatusJSON.Context.load(devRoot: devRoot, config: config)
            let largeContext = (config?.contextCompaction ?? ContextCompactionSettings()).effectiveMinContextTokens
            // The releases sessions work on (crow#2017), for each one's card and
            // the Inbox. What one waits for is a reason its session needs you.
            let releaseRows = releases?.sessionsJSON() ?? .array([])
            let releaseWaits = releases.map { _ in ReleaseRPC.waits(in: releaseRows) }
            let (rows, contextSources): ([[String: JSONValue]], [SessionContextReport.Source]) = await MainActor.run {
                if let releaseWaits { appState.releaseWaits = releaseWaits }
                // One pass per poll. Newest open item wins when more than one
                // Scratch points at the same Manager (Explore itself is 1:1;
                // a later `todo link` is the one just attached).
                let openScratchBySession = linkedOpenScratchBySession(
                    TodoRepository(store: store).all())
                // One tmux read per poll for every session's `agent_state`
                // exit check (CROW-1475), not one per session.
                let paneCommands = TerminalRouter.paneCurrentCommands()
                // Where each session's transcript is, for `context` below.
                let contextSources = appState.sessions.compactMap {
                    SessionContextReport.source(for: $0, appState: appState)
                }
                let issues = appState.assignedIssueLookup()
                var rows = appState.sessions.map { session -> [String: JSONValue] in
                    // Board issue linked to this session (exact ticket URL, plus
                    // the Jira-key fallback). Also backs `labels` below.
                    let issue = issues.issue(for: session)
                    var object: [String: JSONValue] = [
                        "id": .string(session.id.uuidString),
                        "name": .string(session.name),
                        "status": .string(session.status.rawValue),
                        "kind": .string(session.kind.rawValue),
                        // The primary Manager (fixed `managerSessionID`) cannot be
                        // handed off — it reconciles via Settings + restart. Extra
                        // Managers can (CROW-1283); the web menu gates its "Switch
                        // agent…" item on this flag. Additive; older clients ignore it.
                        "is_primary_manager": .bool(session.id == AppState.managerSessionID),
                        "agent_kind": .string(session.agentKind.rawValue),
                        // `terminal` or `sdk` (#1614). Additive; older clients ignore it.
                        "agent_runtime": .string(session.agentRuntime.rawValue),
                        // Whether `set-runtime` moves this session's kind and
                        // harness (crow#1873): the web UI's runtime pill
                        // reads it. Additive; older clients ignore it.
                        "runtime_switchable": .bool(session.runtimeSwitchable),
                        // An SDK session's detached runner (crow#1618); null
                        // for terminal sessions.
                        "agent_runner": AgentRunnerInfo.field(for: session, runtime: agentRuntime),
                        // The SDK message queue and the chosen model, effort and mode
                        // (crow#1631); null for terminal sessions.
                        "agent_queue": AgentMessageQueue.field(for: session),
                        "agent_options": AgentMessageQueue.optionsField(for: session),
                        "agent_display_name": .string(CrowAttribution.agentDisplayName(for: session.agentKind)),
                        "locked": .bool(session.locked),
                        // The MCP write opt-out (CROW-1562); the web session
                        // menu's "Block MCP writes" item reads it.
                        "mcp_writes_blocked": .bool(session.mcpWritesBlocked),
                        "auto_merge": .bool(session.autoMergeEnabledAt != nil),
                        "ticket_title": session.ticketTitle.map { .string($0) } ?? .null,
                        "ticket_url": session.ticketURL.map { .string($0) } ?? .null,
                        "ticket_badge": session.ticketBadgeLabel.map { .string($0) } ?? .null,
                        // Linked issue's open/closed state (#792) — drives the
                        // sidebar ticket pill's closed color, parity with the
                        // merged-PR pill. Null when no board issue matches.
                        "ticket_state": issue.map { .string($0.state) } ?? .null,
                        "provider": session.provider.map { .string($0.rawValue) } ?? .null,
                        "review_author": session.reviewAuthor.map { .string($0) } ?? .null,
                        // Org-goal tag (#723; ADR 0008 follow-up 8) — drives the
                        // web tag display (sidebar badge + detail header). The
                        // computed `alignment_weight` / `ticket_priority` are
                        // intentionally NOT sent: nothing on the web renders
                        // them today, so shipping them in every poll to every
                        // client was dead payload. A future consumer (scorecard
                        // / session strip) can add them back alongside its use.
                        "org_goal": session.orgGoal.map { .string($0) } ?? .null,
                        // Explore-mode tag (CROW-1149) — drives the board/sidebar
                        // "Exploring" badge so a bootstrap-only session isn't
                        // mistaken for a build. Additive; older clients ignore it.
                        "is_explore": .bool(session.isExplore),
                        // An epic's cascade session: its card on the board opens it.
                        "is_cascade": .bool(session.isCascade),
                        // Extra-Manager workspace tag (CROW-1382) — drives the
                        // sidebar row's workspace label. Null for untagged and
                        // non-Manager sessions; the name is null when the tagged
                        // workspace has since been removed.
                        "manager_workspace_id": session.managerWorkspaceTag.map { .string($0.uuidString) } ?? .null,
                        "manager_workspace_name": session.managerWorkspaceTag.flatMap { workspaceNames[$0] }
                            .map { .string($0) } ?? .null,
                        // Project-board "In Review" permission gate — mirrors the
                        // retired native `canSetProjectStatus(for:)` (GitHub/Jira
                        // yes, GitLab no). Gates the web "In Review" button (CROW-749).
                        "can_set_project_status": .bool(tracker?.canSetProjectStatus(for: session) ?? false),
                        // Every agent conversation the session ran (CROW-1476),
                        // the same array `get-session` returns.
                        "agent_conversations": AgentConversationRPC.conversationsJSON(session),
                    ]
                    // The session that spawned it (crow#1820), whether or not
                    // that session still exists; null when none was recorded.
                    // The web sidebar nests the row under it (crow#1984).
                    object["parent_session_id"] = session.parentSessionID.map { .string($0.uuidString) } ?? .null
                    // Once that one is deleted, the nearest session above it
                    // that still exists: the nesting goes on from there
                    // (crow#2032). Null while the parent exists.
                    object["family_parent_id"] = session.familyParentID.map { .string($0.uuidString) } ?? .null
                    // Whether its parent gets child notices from it: true or
                    // false for a child `spawn-child` started, null for every
                    // other session (crow#1831). The web's Stop asks about the
                    // first kind only.
                    object["notify_parent"] = session.isSpawnedChild ? .bool(session.notifiesParent) : .null
                    // The Corveil dispatch run that started it and who asked
                    // (crow#1824), for the session header; null otherwise.
                    object["dispatch_run_id"] = session.dispatchRunID.map { .string($0) } ?? .null
                    object["dispatch_requested_by"] = session.dispatchRequestedBy.map { .string($0) } ?? .null
                    // Second PRs it opened that no session watches (crow#1833):
                    // the Inbox's offer cards. Only when it has some.
                    if let offers = appState.prOffers[session.id], !offers.isEmpty {
                        object["pr_offers"] = .array(offers.map(SecondPROffers.json))
                    }
                    // The session's snooze (crow#1828): the sidebar's Snoozed
                    // section and Woke pill read these.
                    object.merge(SessionSnoozeJSON.fields(for: session), uniquingKeysWith: { _, new in new })
                    // Gateway traffic + transcript upload. Base URL, key ids/names,
                    // org names and text only — `list-sessions` is remote-readable
                    // (see the ⚠️ REDACTION note on `RecordingStatusJSON`).
                    if let recording { object["recording"] = recording.row(for: session, appState: appState) }
                    // The merge setting, and whether it waits on the operator
                    // (crow#1977): the web's row, header and Inbox read these.
                    object.merge(
                        SessionAutonomyJSON.fields(for: session, appState: appState, config: config),
                        uniquingKeysWith: { _, new in new })
                    // Why a review ended without a verdict (crow#1921).
                    object["review_failure"] = session.reviewFailure.map { .string($0) } ?? .null
                    // Crow stopped prompting about its review (crow#1919).
                    object["review_prompt_stop"] = ReviewPromptStopJSON.field(for: session, appState: appState)
                    if let worktree = appState.primaryWorktree(for: session.id) {
                        object["repo"] = .string(worktree.repoName)
                        object["branch"] = .string(worktree.branch)
                        object["worktree_path"] = .string(worktree.worktreePath)
                    }
                    // Issue/PR/repo links for the detail header (from the store).
                    // Primary only: secondary links (crow#1757) are tiles in
                    // the Artifacts strip, from `list-artifacts`.
                    let links = appState.links(for: session.id)
                    if !links.isEmpty {
                        object["links"] = .array(links.map { link in
                            .object([
                                "label": .string(link.label),
                                "url": .string(link.url),
                                "type": .string(link.linkType.rawValue),
                            ])
                        })
                    }
                    // Ticket/review labels for the sidebar row's label pills —
                    // restores native `SessionRow`'s LabelPillsView, which read
                    // the same `labels(forSession:)` source (CROW-773).
                    let labels = appState.labels(forSession: session, issue: issue)
                    if !labels.isEmpty {
                        object["labels"] = .array(labels.map { label in
                            .object([
                                "name": .string(label.name),
                                "color": label.color.map { .string($0) } ?? .null,
                            ])
                        })
                    }
                    // Scratch item Explore linked to this Manager (CROW-1288). The
                    // detail header offers "Mark Scratch Done" from it. Omitted once
                    // the item is done, and omitted for non-managers — `todo work`
                    // links a work session, which is a different surface.
                    if session.kind == .manager, let scratch = openScratchBySession[session.id] {
                        object["linked_scratch"] = .object([
                            "id": .string(scratch.id.uuidString),
                            "text": .string(scratch.text),
                            "state": .string(scratch.state.rawValue),
                        ])
                    }
                    // Hook-driven activity (persisted) → sidebar dot parity.
                    let hook = appState.hookState(for: session.id)
                    object["activity"] = .string(hook.activityState.rawValue)
                    if let notification = hook.pendingNotification {
                        object["attention"] = .string(notification.notificationType)
                        // When the wait started. Already persisted on
                        // `HookNotification` and previously dropped here; emitted so
                        // "waiting" can be told from "waiting too long" (CROW-1004,
                        // `list_stuck_sessions`). Additive — the web client ignores
                        // keys it doesn't read.
                        object["attention_since"] = .string(
                            SharedISO8601.plain.string(from: notification.timestamp))
                    }
                    // Readiness for input (CROW-1475): the same fields, from the
                    // same code, as `get-session`.
                    object.merge(
                        AgentStateReport.fields(for: session, appState: appState, paneCommands: paneCommands),
                        uniquingKeysWith: { _, new in new })
                    // What it needs the operator for, and which of the four
                    // sections that puts it in (crow#1987).
                    object.merge(
                        SessionNeeds.fields(for: session, needs: SessionNeeds.needs(
                            for: session, appState: appState, config: config, paneCommands: paneCommands)),
                        uniquingKeysWith: { _, new in new })
                    // When the session last came back to the operator: the
                    // sidebar's inbox order (crow#1819). Every session kind.
                    object["inbox_at"] = SessionInboxTime.field(
                        SessionInboxTime.inboxAt(for: session, appState: appState))
                    return object
                }
                // A parent's children (crow#1830): read from the children's
                // finished rows, so each child's `pill` is what its own row
                // draws.
                SessionChildren.attach(to: &rows, appState: appState)
                return (rows, contextSources)
            }
            // Context size (CROW-1493), the same object `get-session` returns.
            // Read here, off the MainActor (#892); a session's transcript is
            // re-parsed only when its size or mtime moved since the last poll.
            let contexts = SessionContextReport.snapshots(for: contextSources)
            let items: [JSONValue] = rows.map { row in
                var object = row
                let id = row["id"]?.stringValue.flatMap(UUID.init(uuidString:))
                object["context"] = SessionContextReport.json(
                    id.flatMap { contexts[$0] }, largeThreshold: largeContext)
                return .object(object)
            }
            // The Inbox's cards that are no session, less the dismissed ones.
            let dismissed = store.data.inboxDismissals ?? [:]
            let failing = await MainActor.run {
                InboxDismissals.failing(
                    InboxDismissals.jobs(config: config, sharedJobs: sharedJobs), dismissed: dismissed)
            }
            return [
                "sessions": .array(items), "flags": globalFlagsJSON(config),
                // Jobs that keep failing (crow#1980): this machine's own, then
                // the shared ones it ran.
                "failing_jobs": JobRPC.failingJobsJSON(failing),
                // Repos whose merges cost well above their normal, or whose
                // held PR got an unasked suite (crow#1982), for the Inbox too.
                "merge_alerts": await MainActor.run { mergeNumbers?.alertsJSON(dismissed: dismissed) } ?? .array([]),
                // AWS profiles that sessions wait on (crow#2014), for the
                // Inbox's sign-in cards.
                "aws_waits": await MainActor.run { awsSignIn?.inboxJSON() } ?? .array([]),
                "releases": InboxDismissals.releases(releaseRows, dismissed: dismissed),
            ]
        },

        // Terminal-surface ops (rename / (re)launch agent / retry readiness /
        // restart Manager / restart tmux server). Forwarded to the app when it's
        // running (its SessionService owns the surface); with the app down the
        // daemon runs them on its OWN SessionService. Needs tmux; without a
        // SessionService they error, as before (ADR 0007; CROW-581, Stage 3b/F).
        "rename-terminal": { params in
            guard let sidStr = params["session_id"]?.stringValue, let sid = UUID(uuidString: sidStr),
                  let tidStr = params["terminal_id"]?.stringValue, let tid = UUID(uuidString: tidStr),
                  let name = params["name"]?.stringValue else {
                throw DaemonRPCError.invalidParams("session_id, terminal_id, name required")
            }
            guard let sessionService else {
                throw DaemonRPCError.applicationError("Renaming a terminal requires tmux on the daemon host")
            }
            let ok = await MainActor.run { sessionService.renameTerminal(sessionID: sid, terminalID: tid, name: name) }
            return ["ok": .bool(ok)]
        },
        "launch-agent": { params in
            guard let tidStr = params["terminal_id"]?.stringValue, let tid = UUID(uuidString: tidStr) else {
                throw DaemonRPCError.invalidParams("terminal_id required")
            }
            guard let sessionService else {
                throw DaemonRPCError.applicationError("Launching an agent requires tmux on the daemon host")
            }
            await MainActor.run { sessionService.launchAgent(terminalID: tid) }
            return ["ok": .bool(true)]
        },
        "retry-readiness": { params in
            guard let tidStr = params["terminal_id"]?.stringValue, let tid = UUID(uuidString: tidStr) else {
                throw DaemonRPCError.invalidParams("terminal_id required")
            }
            guard let sessionService else {
                throw DaemonRPCError.applicationError("Retrying readiness requires tmux on the daemon host")
            }
            await MainActor.run { sessionService.retryReadiness(terminalID: tid) }
            return ["ok": .bool(true)]
        },
        "restart-manager": { params in
            guard let sessionService else {
                throw DaemonRPCError.applicationError("Restarting the Manager requires tmux on the daemon host")
            }
            await MainActor.run { sessionService.restartManager(devRoot: devRoot) }
            return ["ok": .bool(true)]
        },
        // Mid-session agent switch when credits run out (CROW-627). Preserves
        // session/worktree/ticket; replaces the managed agent terminal and
        // seeds the incoming agent with a handoff prompt.
        "handoff-agent": { params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr),
                  let kindStr = params["agent_kind"]?.stringValue, !kindStr.isEmpty else {
                throw DaemonRPCError.invalidParams("session_id and agent_kind required")
            }
            let targetKind = AgentKind(rawValue: kindStr)
            let note = params["note"]?.stringValue
            guard let sessionService else {
                throw DaemonRPCError.applicationError("Agent handoff requires tmux on the daemon host")
            }
            do {
                let terminalID = try await sessionService.handoffAgent(
                    sessionID: id, to: targetKind, note: note)
                return [
                    "session_id": .string(idStr),
                    "agent_kind": .string(targetKind.rawValue),
                    "terminal_id": .string(terminalID.uuidString),
                ]
            } catch let error as AgentHandoffError {
                throw DaemonRPCError.applicationError(error.localizedDescription)
            }
        },
        // Move a work session's conversation between the terminal and the SDK
        // runtime (crow#1624): stop one runtime, resume the same conversation
        // by id on the other. `force` switches a session that is mid-turn.
        "set-runtime": { params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw DaemonRPCError.invalidParams("session_id required")
            }
            guard let raw = params["runtime"]?.stringValue, let runtime = AgentRuntime(rawValue: raw) else {
                throw DaemonRPCError.invalidParams("runtime must be terminal or sdk")
            }
            let force = params["force"]?.boolValue ?? false
            guard let sessionService else {
                throw DaemonRPCError.applicationError("Switching runtimes requires tmux on the daemon host")
            }
            do {
                return try await sessionService.setRuntime(sessionID: id, to: runtime, force: force).json
            } catch let error as RuntimeSwitchError {
                throw error == .sessionNotFound
                    ? DaemonRPCError.invalidParams(error.localizedDescription)
                    : DaemonRPCError.applicationError(error.localizedDescription)
            }
        },
        "restart-tmux-server": { params in
            guard let sessionService else {
                throw DaemonRPCError.applicationError("Restarting the tmux server requires tmux on the daemon host")
            }
            await MainActor.run { sessionService.restartTmuxServer() }
            return ["ok": .bool(true)]
        },
        // Reload the bundled tmux config into the live server (`tmux source-file`)
        // without restarting it — windows/sessions are unaffected. Mirrors the old
        // desktop app's "Reload tmux config" menu item (CROW-593).
        "reload-tmux-config": { params in
            guard sessionService != nil else {
                throw DaemonRPCError.applicationError("Reloading tmux config requires tmux on the daemon host")
            }
            if let err = await TmuxBackend.shared.reloadBundledConfig() {
                throw DaemonRPCError.applicationError(err)
            }
            return ["ok": .bool(true)]
        },

        "add-worktree": { params in
            guard let idStr = params["session_id"]?.stringValue, let sessionID = UUID(uuidString: idStr),
                  let repo = params["repo"]?.stringValue, !repo.isEmpty,
                  let path = params["path"]?.stringValue, !path.isEmpty,
                  let branch = params["branch"]?.stringValue, !branch.isEmpty else {
                throw DaemonRPCError.invalidParams("session_id, repo, path, branch required (non-empty)")
            }
            // Defense-in-depth: a leading-dash branch would be parsed as an option
            // by `git ls-remote --heads origin <branch>` (option injection).
            guard !branch.hasPrefix("-") else {
                throw DaemonRPCError.invalidParams("branch must not start with '-'")
            }
            // Don't persist a worktree row for a session that doesn't exist.
            let sessionKind = await MainActor.run { appState.sessions.first { $0.id == sessionID }?.kind }
            guard let sessionKind else {
                throw DaemonRPCError.invalidParams("Unknown session_id (no such session)")
            }
            // Layout guard (CROW-1396), which subsumes the old path-traversal
            // check: the worktree must be `{devRoot}/{workspace}/{dir}` for a
            // configured workspace, or a review clone. The workspace is derived
            // from this path alone, so a worktree anywhere else silently loses
            // its gateway, instructions and session-log upload. Checked before
            // anything is created; existing rows are never re-checked.
            let (config, configReadable) = loadConfigReportingReadability(devRoot: devRoot)
            if case .failure(let rejection) = WorktreePathPolicy.validate(
                path, devRoot: devRoot, workspaceNames: config.workspaces.map(\.name)
            ) {
                throw DaemonRPCError.invalidParams(
                    configReadable
                        ? rejection.message
                        : rejection.message + " (\(devRoot)/.claude/config.json could not be read, so no workspaces were found.)")
            }
            let repoPath = params["repo_path"]?.stringValue ?? path
            guard Validation.isPathWithinRoot(repoPath, root: devRoot) else {
                throw DaemonRPCError.invalidParams("repo_path must be within the configured devRoot")
            }
            // Unlike the app (which records metadata and lets `setup.sh` create
            // the worktree), the daemon materializes it here via CrowGit — this
            // exercises the reused git layer end-to-end on Linux (CROW-581).
            // When setup.sh (or the user) already created the checkout, register
            // metadata only — do not fail or re-run git worktree add.
            let gitMarker = (path as NSString).appendingPathComponent(".git")
            let alreadyMaterialized = FileManager.default.fileExists(atPath: gitMarker)
            if alreadyMaterialized {
                // setup.sh made it moments ago, before its agent starts.
                // `createWorktree` does this itself.
                FreshGitIndex.settleSoon(checkout: path)
            } else {
                do {
                    try await git.forClone(at: repoPath).createWorktree(repoPath: repoPath, worktreePath: path, branch: branch)
                } catch {
                    throw DaemonRPCError.applicationError("git worktree add failed: \(error.localizedDescription)")
                }
            }
            // CROW-1785: a repo that tracks `.claude/settings.local.json` would
            // see Crow's per-session writes as changes — blocking auto-rebase
            // and inviting a commit of the gateway key. Hide them from git in
            // this worktree and tell the caller how to fix the repo. Work and
            // job sessions only, like the launch path: a review clone never
            // commits or rebases.
            let trackedSettings: TrackedLocalSettings.Status =
                (sessionKind == .work || sessionKind == .job)
                    ? TrackedLocalSettings.protect(worktreePath: path) : .notTracked
            if trackedSettings != .notTracked {
                CrowLog.info("[add-worktree] .claude/settings.local.json in \(path): \(trackedSettings)")
            }
            let requestedPrimary = params["primary"]?.boolValue ?? false
            return await MainActor.run {
                // First worktree of a session is primary even without `--primary`
                // (CROW-1218). PR auto-link and launch both key off the primary
                // (falling back to the first row); leaving the first unmarked
                // meant a Manager that forgot the flag still stored a branch
                // Crow would not treat as the session's.
                let isPrimary = requestedPrimary
                    || (appState.worktrees[sessionID] ?? []).isEmpty
                let worktree = SessionWorktree(
                    sessionID: sessionID, repoName: repo, repoPath: repoPath, worktreePath: path,
                    branch: branch, isPrimary: isPrimary)
                appState.worktrees[sessionID, default: []].append(worktree)
                store.mutate { $0.worktrees.append(worktree) }
                var result: [String: JSONValue] = [
                    "worktree_id": .string(worktree.id.uuidString),
                    "session_id": .string(idStr),
                    "path": .string(path),
                    "primary": .bool(isPrimary),
                ]
                if let warning = TrackedLocalSettings.warning(for: trackedSettings) {
                    result["warning"] = .string(warning)
                }
                return result
            }
        },

        // Write-actions: forwarded to the desktop app (source of truth) when it's
        // running, so its side effects run and its newer state isn't clobbered;
        // handled locally only when the app is off (daemon owns the store then).
        "set-status": { params in
            @Sendable func write(_ id: UUID, _ status: SessionStatus) async throws -> [String: JSONValue] {
                try await MainActor.run {
                    guard let idx = appState.sessions.firstIndex(where: { $0.id == id }) else {
                        throw DaemonRPCError.applicationError("Session not found")
                    }
                    let snooze = sessionService?.snooze ?? SessionSnoozeController(appState: appState, store: store)
                    // `paused` is an older Crow's word for setting a session
                    // aside: it is snoozed with no end time (crow#1987), and
                    // nothing stores it. One that is finished is reopened
                    // first, as it was then.
                    if status == .paused {
                        if !SessionSnooze.isOpen(appState.sessions[idx]) {
                            storeSessionStatus(id, .active, appState: appState, store: store)
                        }
                        let paused: Session
                        do { paused = try snooze.pause(sessionID: id) } catch {
                            throw DaemonRPCError.applicationError(error.localizedDescription)
                        }
                        var result: [String: JSONValue] = [
                            "session_id": .string(id.uuidString), "status": .string(paused.status.rawValue),
                        ]
                        result.merge(SessionSnoozeJSON.fields(for: paused), uniquingKeysWith: { _, new in new })
                        return result
                    }
                    storeSessionStatus(id, status, appState: appState, store: store)
                    // Back to work ends a snooze, as it ended a pause.
                    if status == .active { _ = try? snooze.unsnooze(sessionID: id) }
                    // The attention record's durable copy (crow#1812), as
                    // `updateSessionStatus` takes it.
                    if status == .completed || status == .archived {
                        sessionService?.attention.snapshot(sessionID: id)
                    }
                    var result: [String: JSONValue] = [
                        "session_id": .string(id.uuidString), "status": .string(status.rawValue),
                    ]
                    // Completing it is the operator's call: the children
                    // keep running, and the answer says how many there are
                    // (crow#1830).
                    if status == .completed {
                        result["live_children"] = .int(SessionChildren.liveCount(of: id, in: appState.sessions))
                    }
                    return result
                }
            }
            // MCP `set_session_status` (CROW-1564): the same write, behind the
            // ADR 0019 CROW-1561 guards. See `EngineMCPGuard.setSessionStatus`.
            let origin: MCPWriteOrigin?
            do { origin = try MCPWriteOrigin.from(params: params) } catch {
                throw DaemonRPCError.invalidParams(error.localizedDescription)
            }
            if let origin {
                return try await mapRPCError {
                    try await EngineMCPGuard.setSessionStatus(
                        origin: origin, rpc: "set-status", params: params, appState: appState, apply: write)
                }
            }
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr),
                  let statusStr = params["status"]?.stringValue, let status = SessionStatus(rawValue: statusStr) else {
                throw DaemonRPCError.invalidParams("session_id and status required")
            }
            // crow#1831: archiving a parent with `with_children` archives the
            // live children `spawn-child` started from it too; without it, the
            // answer asks about them in a `warning`. Sessions that only record
            // the parent are never touched.
            let withChildren: Bool
            do { withChildren = try ChildSpawn.withChildren(params) } catch let refusal as ChildSpawnRefusal {
                throw DaemonRPCError.invalidParams(refusal.message)
            }
            if withChildren {
                guard status == .archived else {
                    throw DaemonRPCError.invalidParams(
                        "with_children goes with archived: it archives the session's live children too.")
                }
            }
            var result = try await write(id, status)
            guard status == .archived else { return result }
            let (parent, children) = await MainActor.run {
                (appState.sessions.first(where: { $0.id == id }),
                 ChildSpawn.spawnedLiveChildren(of: id, in: appState.sessions))
            }
            guard let parent, !children.isEmpty else { return result }
            guard withChildren else {
                result["live_children"] = .int(children.count)
                result["warning"] = .string(ChildSpawn.archiveWarning(parent: parent, children: children))
                return result
            }
            var archived: [JSONValue] = []
            for child in children {
                var row: [String: JSONValue] = [
                    "session_id": .string(child.id.uuidString), "name": .string(child.name),
                ]
                do {
                    _ = try await write(child.id, .archived)
                    row["status"] = .string(SessionStatus.archived.rawValue)
                } catch {
                    row["error"] = .string(error.localizedDescription)
                }
                archived.append(.object(row))
            }
            CrowLog.info("[set-status] archived \(parent.name) (\(id.uuidString)) with "
                + ChildSpawn.childCount(children.count))
            result["children"] = .array(archived)
            return result
        },

        // Lock/unlock a session (protects it from auto-cleanup). Mirrors
        // `set-status`: forwarded to the app when running, handled locally
        // otherwise. The web Lock/Unlock action calls this; without it the
        // daemon returned "unknown method" (CROW-593).
        "set-locked": { params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr),
                  let locked = params["locked"]?.boolValue else {
                throw DaemonRPCError.invalidParams("session_id and locked required")
            }
            return try await MainActor.run {
                guard let idx = appState.sessions.firstIndex(where: { $0.id == id }) else {
                    throw DaemonRPCError.applicationError("Session not found")
                }
                // Preserve updatedAt — lock/unlock must not reset the auto-cleanup
                // retention clock (matches the engine's setLocked; review).
                appState.sessions[idx].locked = locked
                store.mutate { data in
                    if let i = data.sessions.firstIndex(where: { $0.id == id }) {
                        data.sessions[i].locked = locked
                    }
                }
                return ["session_id": .string(idStr), "locked": .bool(locked)]
            }
        },

        // Move an extra Manager above or below another (CROW-1294). The primary
        // stays the well-known id — array position does not choose the nav pill,
        // and this verb refuses to move it. Extra Managers are permuted among
        // the indices they already occupy, so work / job / review order is
        // unchanged. One synchronous MainActor read-modify-write.
        "reorder-manager": { params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw DaemonRPCError.invalidParams("session_id required")
            }
            let beforeID = try optionalUUIDParam(params, "before_id")
            let afterID = try optionalUUIDParam(params, "after_id")
            return try await MainActor.run {
                let order: [UUID]
                do {
                    order = try ManagerReorder.extraOrder(
                        moving: id, before: beforeID, after: afterID, in: appState.sessions)
                } catch let error as ManagerReorder.Failure {
                    if case .ambiguousAnchor = error {
                        throw DaemonRPCError.invalidParams(error.description)
                    }
                    throw DaemonRPCError.applicationError(error.description)
                }
                let current = appState.sessions.filter(ManagerReorder.isExtraManager).map(\.id)
                if order != current {
                    appState.sessions = ManagerReorder.apply(extraOrder: order, to: appState.sessions)
                    store.mutate { data in
                        data.sessions = ManagerReorder.apply(extraOrder: order, to: data.sessions)
                    }
                }
                return [
                    "session_id": .string(id.uuidString),
                    "order": .array(order.map { .string($0.uuidString) }),
                ]
            }
        },

        // Forwarded to the app when it's running (its SessionService teardown is
        // the source of truth). With the app down, the daemon runs the same
        // teardown on its OWN SessionService — worktree/branch cleanup, tmux
        // window destroy, store removal — guarding the manager session like the
        // app does. Needs tmux; without a SessionService it errors, as before
        // (ADR 0007; CROW-581, M-E).
        "delete-session": { params in
            guard let sessionService else {
                throw DaemonRPCError.applicationError("Deleting a session requires tmux on the daemon host")
            }
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw DaemonRPCError.invalidParams("session_id required")
            }
            guard id != AppState.managerSessionID else {
                throw DaemonRPCError.applicationError("Cannot delete manager session")
            }
            await sessionService.deleteSession(id: id)
            // It is still there when its folder could not be removed, or when
            // an earlier delete of it is running.
            return try await MainActor.run {
                if let problem = appState.sessionDeletionError[id] {
                    throw DaemonRPCError.applicationError("The session was not deleted: \(problem)")
                }
                if appState.isDeletingSession[id] == true {
                    throw DaemonRPCError.applicationError("The session is already being deleted")
                }
                return ["deleted": .bool(true)]
            }
        },

        // Live PR status (checks/review/merge). Forwarded to the app when it's
        // running; with the app down, read the daemon's OWN `appState.prStatus`
        // — populated by its IssueTracker on every board poll (startBoardPoll) —
        // so the web renders the same PR badge headless. Same 9-field shape as
        // the app's makeEngineRouter (CROW-581, M-E).
        "get-pr-status": { params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw DaemonRPCError.invalidParams("session_id required")
            }
            return await MainActor.run {
                guard let pr = appState.prStatus[id] else { return ["has_pr": .bool(false)] }
                return prStatusJSON(pr)
            }
        },

        // Trigger a PR quick action — forwarded to the app when running; with the
        // app down the daemon dispatches on its OWN AutoRespondCoordinator, which
        // pastes the deterministic prompt into the session's managed tmux
        // terminal (best-effort: silently skips if there's no live sendable
        // managed terminal, exactly like the app). Needs tmux (ADR 0007; M-E).
        // `mergePR` on a GitHub session is the exception: the daemon merges
        // itself and returns `quickActionMergeJSON` (CROW-1598).
        "quick-action": { params in
            guard let autoRespond else {
                throw DaemonRPCError.applicationError("Quick actions require the Crow desktop app or tmux on the daemon host")
            }
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw DaemonRPCError.invalidParams("session_id required")
            }
            guard let actionStr = params["action"]?.stringValue, let action = QuickAction(rawValue: actionStr) else {
                throw DaemonRPCError.invalidParams("action required (fixConflicts, addressChanges, fixChecks, mergePR, reReview)")
            }
            // crow#1812: `crow quick-action` run inside a Crow session passes
            // `from_session`, like `crow send`: another session's, not a touch.
            let source: AttentionSource
            let caller: UUID?
            switch params["from_session"] {
            case nil, .null?:
                source = .operator
                caller = nil
            case let value?:
                guard let raw = value.stringValue, let from = UUID(uuidString: raw) else {
                    throw DaemonRPCError.invalidParams("from_session must be a session UUID")
                }
                source = .session
                caller = from
            }
            // Merge PR merges through the daemon when the session's code
            // backend can (CROW-1598): no agent turn, and it works with the
            // agent exited or rate-limited. `via_agent` is the web's "Ask agent
            // to merge" after a refusal, and GitLab always takes the prompt.
            // Where the merge train acts, no agent merges either (crow#1983).
            var viaAgent = params["via_agent"]?.boolValue ?? false
            if viaAgent, action == .mergePR, await MainActor.run(body: { tracker?.mergesOnTrain(sessionID: id) == true }) {
                viaAgent = false
            }
            if action == .mergePR, !viaAgent,
               await MainActor.run(body: { autoRespond.supportsDirectMerge(sessionID: id) }) {
                let headSha = params["head_sha"]?.stringValue
                    .flatMap { $0.isEmpty ? nil : $0 }
                // Full or abbreviated (7+ hex), matched as a prefix of the
                // head GitHub reports; anything else is a caller bug, not a
                // moved head.
                if let headSha, !PRMergeSnapshot.isCommitSha(headSha) {
                    throw DaemonRPCError.invalidParams("head_sha must be a commit SHA (7-64 hex characters)")
                }
                let result = await autoRespond.mergePRDirectly(sessionID: id, expectedHeadSha: headSha, caller: caller)
                // The PR changed on the host. A merge already shows in
                // `prStatus` (CROW-1602); refresh the board now so it, the
                // stale-PR follow-up and auto-complete catch up without
                // waiting for the next poll.
                if result.changedHost, let tracker { Task { await tracker.refresh() } }
                return quickActionMergeJSON(result)
            }
            // `dispatchManual` silently skips (no managed terminal / surface not
            // ready / no PR link); report that faithfully as `dispatched:false`
            // + a reason instead of a false success, so the web UI can surface an
            // actionable message rather than echoing "dispatched" (#730).
            let result = await MainActor.run {
                // The operator asking directly supersedes auto-rebase's
                // per-head hand-off count (CROW-1453).
                if action == .fixConflicts { tracker?.clearAutoRebaseConflictHandoff(sessionID: id) }
                let result = autoRespond.dispatchManual(action: action, sessionID: id)
                // The click is the touch (crow#1812), sent now or held until
                // the agent can take it. Counted here, not where the prompt
                // goes in: Crow's own auto-rebase and CI-queue dispatches send
                // it the same way. SDK sessions only, as every touch.
                if result.isSent || result.isHeld {
                    sessionService?.attention.noteInput(sessionID: id, .quickAction, source: source)
                }
                return result
            }
            if result.isHeld, let reason = result.skipReason {
                // CROW-1541 / CROW-1540: queued behind the usage limit or an exited agent, not dropped.
                return ["dispatched": .bool(false), "held": .bool(true),
                        "action": .string(action.rawValue), "reason": .string(reason)]
            }
            if let reason = result.skipReason {
                return ["dispatched": .bool(false), "action": .string(action.rawValue), "reason": .string(reason)]
            }
            return ["dispatched": .bool(true), "action": .string(action.rawValue)]
        },

        // Open the session's primary worktree in VS Code on the daemon host —
        // restores the retired native "Open in VS Code" button (CROW-749). Gated
        // to loopback callers in `RPCWebSocketHandler.localOnlyDenial` since it
        // launches a GUI app on the host. Shown by the web only when the `code`
        // CLI is present (see `vs_code_available` in get-config).
        "open-in-vscode": { params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw DaemonRPCError.invalidParams("session_id required")
            }
            let path = await MainActor.run { appState.primaryWorktree(for: id)?.worktreePath }
            guard let path else {
                throw DaemonRPCError.applicationError("No worktree for session")
            }
            guard let code = SessionService.findVSCodeBinary() else {
                throw DaemonRPCError.applicationError("VS Code CLI not found")
            }
            do {
                try launchHostProcess(code, [path])
            } catch {
                throw DaemonRPCError.applicationError("Failed to launch VS Code: \(error.localizedDescription)")
            }
            return ["opened": .bool(true)]
        },

        // Open a host Terminal window at the session's primary worktree —
        // restores the retired native "Open Terminal" button (CROW-749). macOS
        // only (native used NSWorkspace); loopback-gated like `open-in-vscode`.
        "open-terminal": { params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw DaemonRPCError.invalidParams("session_id required")
            }
            let path = await MainActor.run { appState.primaryWorktree(for: id)?.worktreePath }
            guard let path else {
                throw DaemonRPCError.applicationError("No worktree for session")
            }
            #if os(macOS)
            do {
                // `--` terminates option parsing so an unusual worktree path can
                // never be read as an `open` flag (defense in depth; review Green).
                try launchHostProcess("/usr/bin/open", ["-a", "Terminal", "--", path])
            } catch {
                throw DaemonRPCError.applicationError("Failed to open Terminal: \(error.localizedDescription)")
            }
            return ["opened": .bool(true)]
            #else
            throw DaemonRPCError.applicationError("Opening a host terminal is only supported on macOS")
            #endif
        },

        // Board data (Ticket Board / Reviews) is in-memory on the app
        // (IssueTracker), so these reads are forward-only.
        // Coding agents are registered in the daemon's own AgentRegistry at
        // startup, so `list-agents` answers locally — no app required (CROW-581).
        // Returns **all known** agents, each with an `available` flag + `binary`
        // token, so the pickers can grey out off-PATH ones with a help tooltip
        // instead of hiding them (#879).
        "list-agents": { _ in
            await MainActor.run {
                let items: [JSONValue] = AgentRegistry.shared.agentListings().map { a in
                    .object([
                        "kind": .string(a.kind.rawValue),
                        "name": .string(a.displayName),
                        "default": .bool(a.isDefault),
                        "available": .bool(a.available),
                        "binary": .string(a.binary),
                    ])
                }
                return ["agents": .array(items)]
            }
        },
        // Per-session generated images and videos from the scratch dir, and
        // the decision pages the session published (#1715). Local +
        // read-only — the browser then GETs each file's `url` from the
        // sandboxed /artifacts route (CROW-593, #1592); a page's `url` is its
        // claude.ai address, opened in a new tab and never served here.
        "list-artifacts": { params in
            guard let sessionID = params["session_id"]?.stringValue else {
                throw DaemonRPCError.invalidParams("session_id required")
            }
            let fmt = ISO8601DateFormatter()
            // Absolute on-disk location, for `crow list-artifacts` and for agents
            // that wrote here via $CROW_ARTIFACTS_DIR — the `url` below is only
            // resolvable against the daemon's own web server, so a shell caller
            // can do nothing with it. Computed here rather than in the CLI
            // because ArtifactPaths owns the $TMPDIR convention and a CLI
            // process's $TMPDIR need not match a launchd-spawned crowd's (#819).
            let dir = Artifacts.dir(sessionID: sessionID)
            var images: [JSONValue] = []
            var files: [JSONValue] = []
            for item in Artifacts.list(sessionID: sessionID) {
                let encoded = item.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.name
                var object: [String: JSONValue] = [
                    "name": .string(item.name),
                    "size": .int(item.size),
                    "mtime": .string(fmt.string(from: item.mtime)),
                    "url": .string("/artifacts/\(sessionID)/\(encoded)"),
                ]
                if let dir {
                    object["path"] = .string(dir.appendingPathComponent(item.name).path)
                }
                // `images` keeps its pre-#1592 shape and contents (images only),
                // so an older client never meets a video it would render as an
                // <img>. `files` is every servable artifact, tagged with its kind.
                if item.kind == .image { images.append(.object(object)) }
                object["kind"] = .string(item.kind.rawValue)
                // Size and millisecond mtime (#1772): `mtime` above is whole
                // seconds, too coarse to tell a quick rewrite apart. The web
                // UI keys its tiles on it and versions image URLs with it. The
                // same token as the image's ETag.
                object["version"] = .string(Artifacts.version(size: item.size, mtime: item.mtime))
                files.append(.object(object))
            }
            var result: [String: JSONValue] = ["images": .array(images), "files": .array(files)]
            // Omitted (along with every `path`) when session_id isn't a UUID —
            // Artifacts.dir's traversal guard. Kept as an empty list rather than
            // an error to preserve the web caller's behavior; the CLI validates
            // the UUID client-side before it ever gets here.
            if let dir { result["dir"] = .string(dir.path) }
            // The pages this session registered (`crow page register`, whose
            // --session defaults to $CROW_SESSION_ID), exactly as
            // `page-list --session` returns them, each tagged `kind: "page"`.
            // A list of their own, not entries in `files`: a page has no
            // `path` and no /artifacts url, and an older client would draw a
            // `files` entry as an <img>. A registry that can't be read lists
            // none, so a broken pages.json never empties the strip's files;
            // `crow page list` reports it.
            var pages: [JSONValue] = []
            if let session = UUID(uuidString: sessionID)?.uuidString,
               let listed = try? await listedPageJSON(
                   registry: PageRegistry(devRoot: devRoot), surface: nil, session: session,
                   appState: appState) {
                pages = listed.map { page in
                    guard var object = page.objectValue else { return page }
                    object["kind"] = .string("page")
                    return .object(object)
                }
            }
            result["pages"] = .array(pages)
            // The session's secondary links (crow#1757): pages it produced or
            // pointed at, pinned first, then newest first. Hidden ones, and
            // ones that repeat a primary link or the ticket, are left out.
            // Only http(s) URLs, the same rule as the header's chips.
            var links: [JSONValue] = []
            if let session = UUID(uuidString: sessionID) {
                links = await MainActor.run {
                    appState.visibleSecondaryLinks(for: session)
                        .filter { $0.url.lowercased().hasPrefix("http://") || $0.url.lowercased().hasPrefix("https://") }
                        .map { link in
                            var object: [String: JSONValue] = [
                                "id": .string(link.id.uuidString),
                                "label": .string(link.label),
                                "url": .string(link.url),
                                "kind": .string("link"),
                            ]
                            if link.isPinned { object["pinned"] = .bool(true) }
                            return .object(object)
                        }
                }
            }
            result["links"] = .array(links)
            return result
        },
        // Best-effort tmux pane tail for the session-switcher preview card
        // (CROW-976). Returns plain text or null — never errors on a missing pane.
        "get-session-terminal-preview": { params in
            guard let sidStr = params["session_id"]?.stringValue,
                  let sid = UUID(uuidString: sidStr) else {
                throw DaemonRPCError.invalidParams("session_id required")
            }
            guard let cockpit else {
                return ["preview": .null]
            }
            let windowIndex: Int? = await MainActor.run {
                appState.terminalPreviewWindowIndex(for: sid)
            }
            guard let index = windowIndex,
                  let preview = cockpit.previewText(windowIndex: index) else {
                return ["preview": .null]
            }
            return ["preview": .string(preview)]
        },
    ]
    return handlers
}

/// Write a session's status, for `set-status`. The operator has dealt with a
/// review that failed, so its failure goes with it (crow#1987).
@MainActor
private func storeSessionStatus(_ id: UUID, _ status: SessionStatus, appState: AppState, store: JSONStore) {
    let now = Date()
    func write(_ sessions: inout [Session]) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[i].status = status
        sessions[i].updatedAt = now
        sessions[i].reviewFailure = nil
    }
    write(&appState.sessions)
    store.mutate { write(&$0.sessions) }
}
