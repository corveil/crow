import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

/// Session reads, ticket metadata, and `list-worktrees`.
///
/// Extracted from `makeEngineRouter`'s dictionary literal (CROW-1174). These
/// methods have no daemon registration — `crowd` answers them only via
/// `fallback: makeEngineRouter(ctx)`.
@MainActor
func makeEngineSessionHandlers(
    appState: AppState,
    store: JSONStore,
    sessionService: SessionService,
    tracker: IssueTracker?,
    agentRuntime: (any AgentRuntimeControl)? = nil
) -> [String: CommandRouter.Handler] {
    let capturedAppState = appState
    let capturedStore = store
    let capturedService = sessionService
    let capturedTracker = tracker
    // The explicit annotation is load-bearing, not decoration: a large
    // dictionary of closures without a contextual type blows Swift's
    // type-checker solver budget (CROW-1134 / CROW-1174).
    let handlers: [String: CommandRouter.Handler] = [
        "rename-session": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue,
                  let id = UUID(uuidString: idStr),
                  let name = params["name"]?.stringValue else {
                throw RPCError.invalidParams("session_id and name required")
            }
            guard Validation.isValidSessionName(name) else {
                throw RPCError.invalidParams("Invalid session name (max \(Validation.maxSessionNameLength) chars, no control characters)")
            }
            return try await MainActor.run {
                // Route through the service (not a direct name write) so the
                // rename also pushes `/rename <name>` to the running agent
                // (Manager terminals for any agent that supports rename;
                // Claude `--rc` workers for the claude.ai panel label).
                // The web/CLI RPC path skipped that before (CROW-593 / CROW-629).
                guard capturedService.renameSession(sessionID: id, name: name) else {
                    throw RPCError.applicationError("Session not found")
                }
                return ["session_id": .string(idStr), "name": .string(name)]
            }
        },

        "select-session": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue,
                  let id = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            await MainActor.run { capturedAppState.selectedSessionID = id }
            return ["session_id": .string(idStr)]
        },

        // The operator opened the session (#1621). A run that completed
        // after this is an unseen completion (`unseen_completion` on SDK
        // sessions), and the week before an idle session moves to Later
        // counts from it (crow#1987). The web UI calls it when it opens a
        // session, when a refresh finds something unseen in the open one, and
        // hourly while one stays open.
        "mark-session-visited": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue,
                  let id = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            return try await MainActor.run {
                guard let index = capturedAppState.sessions.firstIndex(where: { $0.id == id }) else {
                    throw RPCError.applicationError("Session not found")
                }
                let at = Date()
                capturedAppState.sessions[index].lastVisitedAt = at
                capturedStore.mutate { data in
                    if let i = data.sessions.firstIndex(where: { $0.id == id }) {
                        data.sessions[i].lastVisitedAt = at
                    }
                }
                let fmt = ISO8601DateFormatter()
                fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return ["session_id": .string(idStr), "visited_at": .string(fmt.string(from: at))]
            }
        },

        "get-session": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            // The recording indicator (CROW-1423) is a debug-mode feature:
            // with it off there is no context, no ledger read and no
            // `recording` field. Loaded off the main actor.
            let recDevRoot = ConfigStore.loadDevRoot()
            let recConfig = recDevRoot.flatMap { ConfigStore.loadConfig(devRoot: $0) }
            let recording = await RecordingStatusJSON.Context.load(devRoot: recDevRoot, config: recConfig)
            // Context size (CROW-1493): the source needs AppState, the
            // transcript read must stay off the MainActor (#892).
            let contextSource = await MainActor.run {
                capturedAppState.sessions.first(where: { $0.id == id })
                    .flatMap { SessionContextReport.source(for: $0, appState: capturedAppState) }
            }
            let contextHit = contextSource.flatMap { SessionContextReport.snapshot(for: $0) }
            let largeThreshold = (recConfig?.contextCompaction ?? ContextCompactionSettings())
                .effectiveMinContextTokens
            return try await MainActor.run {
                guard let s = capturedAppState.sessions.first(where: { $0.id == id }) else {
                    throw RPCError.applicationError("Session not found")
                }
                let fmt = ISO8601DateFormatter()
                // CROW-969: which gateway this session launches with, and where
                // it came from — so a rejected credential can be traced to a
                // workspace without launching a session to find out. A Manager
                // has no worktree and no PR links, so it reports its own
                // gateway — or, when tagged (CROW-1382), `workspace_match:
                // "workspace"` and its workspace's id.
                //
                // ⚠️ `workspaceGatewayMatch`, NOT `workspaceGatewayResolved`:
                // the latter shells out to `op read` with a 15s timeout PER
                // HEADER, and this closure runs on the MainActor — a gateway
                // whose `op` is blocked on a biometric prompt would wedge the
                // whole daemon. The match path is config-read only.
                let match = s.kind == .manager
                    ? capturedService.managerGatewayMatch(for: s)
                    : capturedService.workspaceGatewayMatch(for: id)
                var result: [String: JSONValue] = [
                    "id": .string(s.id.uuidString),
                    "name": .string(s.name),
                    "status": .string(s.status.rawValue),
                    // `work` / `review` / `job` / `manager`, as on `list-sessions`
                    // rows. The OpenCode V2 state plugin reads it at setup to
                    // turn automations off for `.job`/`.review` (CROW-1526).
                    "kind": .string(s.kind.rawValue),
                    "agent_kind": .string(s.agentKind.rawValue),
                    // `terminal` or `sdk`, as on `list-sessions` rows (#1614).
                    "agent_runtime": .string(s.agentRuntime.rawValue),
                    // An SDK session's detached runner (crow#1618): state,
                    // pid, runner id, whether crowd is connected, protocol and
                    // versions. Null for terminal sessions.
                    "agent_runner": AgentRunnerInfo.field(for: s, runtime: agentRuntime),
                    // The SDK message queue and the chosen model, effort and mode
                    // (crow#1631); null for terminal sessions.
                    "agent_queue": AgentMessageQueue.field(for: s),
                    "agent_options": AgentMessageQueue.optionsField(for: s),
                    // How often the session needed the operator (crow#1812):
                    // touches by kind, other sessions' sends, and the "needs
                    // you" asks with their waits (an open ask's so far). Null
                    // for a terminal session, whose inputs Crow can't count.
                    "attention": SessionAttentionRecorder.field(for: s),
                    "agent_display_name": .string(CrowAttribution.agentDisplayName(for: s.agentKind)),
                    "ticket_url": s.ticketURL.map { .string($0) } ?? .null,
                    "ticket_title": s.ticketTitle.map { .string($0) } ?? .null,
                    "ticket_number": s.ticketNumber.map { .int($0) } ?? .null,
                    "provider": s.provider.map { .string($0.rawValue) } ?? .null,
                    "created_at": .string(fmt.string(from: s.createdAt)),
                    "updated_at": .string(fmt.string(from: s.updatedAt)),
                    "locked": .bool(s.locked),
                    // The MCP write opt-out (CROW-1562).
                    "mcp_writes_blocked": .bool(s.mcpWritesBlocked),
                    // Legacy alias (CROW-569 named this `pinned`); kept for
                    // one release so existing scripts keep working.
                    "pinned": .bool(s.locked),
                    // Org-goal tag + alignment inputs (#723; ADR 0008
                    // follow-up 8) — surfaced here so `crow get-session`
                    // reflects a goal set from the web and matches the
                    // documented read-back contract (docs/cli-reference.md).
                    // Unlike the web `list-sessions` poll (which sends only
                    // `org_goal`), this is a deliberate single-session read,
                    // so the computed `alignment_weight` + `ticket_priority`
                    // ride along too.
                    "org_goal": s.orgGoal.map { .string($0) } ?? .null,
                    "ticket_priority": s.ticketPriority.map { .string($0.rawValue) } ?? .null,
                    "alignment_weight": .double(s.alignmentWeight),
                    "is_explore": .bool(s.isExplore),
                    "is_cascade": .bool(s.isCascade),
                    // ⚠️ REDACTION. `get-session` is NOT in
                    // `RPCWebSocketHandler.localOnlyDenial`, so a remote /rpc
                    // peer reads this. These fields therefore match
                    // `WorkspaceRPC.workspaceJSON` exactly: a `gateway_set`
                    // flag and the non-secret base URL, and nothing else.
                    // Header names and values stay with `crow gateway get`,
                    // which IS local-gated. Adding `headers` here would
                    // silently un-gate a credential.
                    "workspace_id": match?.workspaceID.map { .string($0.uuidString) } ?? .null,
                    "workspace_name": match?.workspaceName.map { .string($0) } ?? .null,
                    "workspace_match": match.map { .string($0.source.rawValue) } ?? .null,
                    "gateway_set": .bool(!(match?.gateway?.isEmpty ?? true)),
                    "gateway_base_url": match?.gateway.map { .string($0.baseURL) } ?? .null,
                    // Whose Crow is reviewing this session's PR
                    // (CROW-1310). Null when nobody's is, or when
                    // this session has no PR status yet.
                    "reviewing_by": capturedAppState.prStatus[id]?.reviewingBy.map { .string($0) } ?? .null,
                    // Every agent conversation this session ran, oldest first
                    // (CROW-1476), so a conversation id in a gateway log or a
                    // transcript file name maps back here. Ids and times only.
                    "agent_conversations": AgentConversationRPC.conversationsJSON(s),
                    // Context size and cache state from the latest model call in
                    // that conversation's transcript (CROW-1493). Numbers and
                    // times only, no transcript text.
                    "context": SessionContextReport.json(contextHit, largeThreshold: largeThreshold),
                ]
                // The session that spawned this one (crow#1820), whether or not
                // that session still exists; null when none was recorded.
                result["parent_session_id"] = s.parentSessionID.map { .string($0.uuidString) } ?? .null
                // True or false for a child `spawn-child` started (whether its
                // parent gets child notices), null otherwise (crow#1831).
                result["notify_parent"] = s.isSpawnedChild ? .bool(s.notifiesParent) : .null
                // The Corveil dispatch run that started it and who asked
                // (crow#1824); null for every session no run started.
                result["dispatch_run_id"] = s.dispatchRunID.map { .string($0) } ?? .null
                result["dispatch_requested_by"] = s.dispatchRequestedBy.map { .string($0) } ?? .null
                // The session's snooze (crow#1828), as on `list-sessions`.
                result.merge(SessionSnoozeJSON.fields(for: s), uniquingKeysWith: { _, new in new })
                // Second PRs it opened that no session watches (crow#1833),
                // as on `list-sessions`.
                if let offers = capturedAppState.prOffers[id], !offers.isEmpty {
                    result["pr_offers"] = .array(offers.map(SecondPROffers.json))
                }
                // Did the agent's traffic reach the gateway, and has its
                // transcript reached Corveil? Base URL, key ids/names, org names
                // and text only (the same redaction line as above).
                if let recording {
                    result["recording"] = recording.row(for: s, appState: capturedAppState)
                }
                // The session's merge setting (crow#1977), as on `list-sessions`.
                result.merge(
                    SessionAutonomyJSON.fields(for: s, appState: capturedAppState, config: recConfig),
                    uniquingKeysWith: { _, new in new })
                // Why a review ended without a verdict (crow#1921).
                result["review_failure"] = s.reviewFailure.map { .string($0) } ?? .null
                // Crow stopped prompting about its review (crow#1919).
                result["review_prompt_stop"] = ReviewPromptStopJSON.field(for: s, appState: capturedAppState)
                // Can the agent take input, and when did it last accept a
                // prompt (CROW-1475)? One tmux read for the pane command.
                let paneCommands = TerminalRouter.paneCurrentCommands()
                result.merge(
                    AgentStateReport.fields(
                        for: s, appState: capturedAppState,
                        paneCommands: paneCommands),
                    uniquingKeysWith: { _, new in new })
                // What it needs the operator for, and which of the sidebar's
                // four sections that puts it in (crow#1987), as on
                // `list-sessions`.
                result.merge(
                    SessionNeeds.fields(for: s, needs: SessionNeeds.needs(
                        for: s, appState: capturedAppState, config: recConfig, paneCommands: paneCommands)),
                    uniquingKeysWith: { _, new in new })
                return result
            }
        },

        // The reverse of `agent_conversations` (CROW-1476): from an agent's own
        // conversation id (a full id, a unique prefix, or a transcript path)
        // to the Crow session that ran it.
        "find-session": { @Sendable params in
            // By `new-session`'s request key (crow#1935). No match is an
            // answer, `session_id: null`, not an error: a crowd from before
            // the key fails this call, which is how setup.sh tells them apart.
            if let value = params["request_key"] {
                guard let key = value.stringValue.flatMap(UUID.init(uuidString:)) else {
                    throw RPCError.invalidParams("request_key must be a UUID")
                }
                return await MainActor.run {
                    let found = capturedAppState.sessions.first { $0.creationKey == key }
                    return [
                        "request_key": .string(key.uuidString),
                        "session_id": found.map { .string($0.id.uuidString) } ?? .null,
                        "name": found.map { .string($0.name) } ?? .null,
                    ]
                }
            }
            let raw = params["agent_session"]?.stringValue
            return try await MainActor.run {
                try AgentConversationRPC.findSession(agentSession: raw, in: capturedAppState.sessions)
            }
        },

        // The per-session MCP opt-out (CROW-1562, ADR 0019 CROW-1561 3d).
        // Reached by the CLI over the socket and the web UI over /rpc. No MCP
        // tool calls it: the ledger row has no `mcp:` flag, and
        // `MCPLedgerExportTests` pins that, so no grant can unblock a session.
        "set-mcp-writes-blocked": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr),
                  let blocked = params["blocked"]?.boolValue else {
                throw RPCError.invalidParams("session_id and blocked required")
            }
            return try await MainActor.run {
                guard capturedAppState.sessions.contains(where: { $0.id == id }) else {
                    throw RPCError.applicationError("Session not found")
                }
                capturedService.setMCPWritesBlocked(id: id, blocked: blocked)
                return ["session_id": .string(idStr), "mcp_writes_blocked": .bool(blocked)]
            }
        },

        // Deprecated alias for `set-locked` (CROW-569 → CROW-573 rename).
        "set-pinned": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr),
                  let locked = params["pinned"]?.boolValue ?? params["locked"]?.boolValue else {
                throw RPCError.invalidParams("session_id and pinned required")
            }
            return try await MainActor.run {
                guard capturedAppState.sessions.contains(where: { $0.id == id }) else {
                    throw RPCError.applicationError("Session not found")
                }
                capturedService.setLocked(id: id, locked: locked)
                return ["session_id": .string(idStr), "locked": .bool(locked)]
            }
        },

        "set-ticket": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            return try await MainActor.run {
                guard let idx = capturedAppState.sessions.firstIndex(where: { $0.id == id }) else {
                    throw RPCError.applicationError("Session not found")
                }
                if let url = params["url"]?.stringValue {
                    capturedAppState.sessions[idx].ticketURL = url
                    // Auto-detect provider from URL
                    if capturedAppState.sessions[idx].provider == nil {
                        let detected = Validation.detectProviderFromURL(url)
                        capturedAppState.sessions[idx].provider = detected
                        // Task-only trackers (Jira/Corveil) have no code
                        // backend — pair with the workspace's code provider.
                        if capturedAppState.sessions[idx].codeProvider == nil, detected?.isTaskOnly == true {
                            let wtPath = capturedAppState.worktrees[id]?
                                .first(where: { $0.isPrimary })?.worktreePath
                                ?? capturedAppState.worktrees[id]?.first?.worktreePath
                            capturedAppState.sessions[idx].codeProvider = SessionService.resolvedCodeProvider(forTask: detected, worktreePath: wtPath)
                        }
                    }
                }
                if let title = params["title"]?.stringValue { capturedAppState.sessions[idx].ticketTitle = title }
                if let num = params["number"]?.intValue { capturedAppState.sessions[idx].ticketNumber = num }
                capturedStore.mutate { data in
                    if let i = data.sessions.firstIndex(where: { $0.id == id }) { data.sessions[i] = capturedAppState.sessions[idx] }
                }
                return ["session_id": .string(idStr)]
            }
        },

        // Set or clear the org-goal tag on a session (#723; ADR 0008
        // follow-up 8). The data model + `SessionService.setOrgGoal` and the
        // `crow set-goal` CLI shipped with #696, but no RPC ever routed the
        // method — this wires the CLI socket *and* the web WebSocket (both
        // share this router) to the mutator.
        //
        // The goal/clear/blank rules mirror the CLI's `validateSetGoal`
        // (CrowCLI Validation.swift) so the two surfaces agree on ONE
        // contract: reject both, neither, and a blank goal. The CLI's
        // `validate()` guards only the CLI path, so for the web this RPC is
        // the sole enforcement point — a missing/typo'd param must error,
        // not silently wipe an existing tag. (The web only ever sends
        // `{goal}` or `{clear:true}` — app.js `setSessionGoal` — so this
        // rejects nothing it emits.) The goal string is additionally held to
        // the same `isValidSessionName` bound (≤256 chars, no control
        // characters) as the sibling free-text handlers (`rename-session`
        // via `SessionService`, daemon `new-session`), since this newly
        // exposes a free-text field to an authenticated *remote* web client
        // that gets re-broadcast in every `list-sessions` payload. Managers
        // are excluded — a server-side-only rule (not from the CLI) matching
        // the web menu: orchestration sessions don't ladder up to an org KPI.
        "set-goal": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            let clear = params["clear"]?.boolValue ?? false
            let rawGoal = params["goal"]?.stringValue
            // Bind `goal` in-pattern (no force-unwrap): the switch is
            // exhaustive over (goal?, clear), and the only arm that yields a
            // value validates it — blank rejected, then the same
            // `isValidSessionName` bound (≤256 chars, no control chars) the
            // sibling free-text handlers keep.
            let goal: String?
            switch (rawGoal, clear) {
            case (.some, true):
                throw RPCError.invalidParams("`goal` and `clear` are mutually exclusive")
            case (nil, false):
                throw RPCError.invalidParams("Exactly one of `goal` or `clear` is required")
            case (.some(let g), false):
                let trimmed = g.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw RPCError.invalidParams("`goal` must not be blank")
                }
                guard Validation.isValidSessionName(trimmed) else {
                    throw RPCError.invalidParams("Invalid goal (max \(Validation.maxSessionNameLength) chars, no control characters)")
                }
                goal = trimmed
            case (nil, true):
                goal = nil
            }
            return try await MainActor.run {
                guard let session = capturedAppState.sessions.first(where: { $0.id == id }) else {
                    throw RPCError.applicationError("Session not found")
                }
                guard session.kind != .manager else {
                    throw RPCError.applicationError("Org goals don't apply to the manager session")
                }
                capturedService.setOrgGoal(id: id, goal: goal)
                return ["session_id": .string(idStr), "org_goal": goal.map { .string($0) } ?? .null]
            }
        },

        "transition-ticket": { @Sendable params in
            // CROW-529: transition a session's linked ticket to a pipeline
            // status (honoring jiraStatusMap for Jira). `setup.sh` calls this
            // at session start to move a Jira work item to its mapped
            // In-Progress status — the GitHub Projects-v2 mutation setup.sh
            // already does has no Jira equivalent without this.
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            guard let toStr = params["to"]?.stringValue,
                  let status = EngineHelpers.ticketStatus(fromArg: toStr) else {
                throw RPCError.invalidParams("`to` required (one of: inProgress, inReview, done)")
            }
            guard let tracker = capturedTracker else {
                throw RPCError.applicationError("Issue tracker not ready")
            }
            await tracker.transitionTicket(sessionID: id, to: status)
            return ["session_id": .string(idStr), "to": .string(status.rawValue)]
        },

        "resync-jira": { @Sendable _ in
            // CROW-529: one-shot remediation for Jira tickets stuck in Backlog
            // because earlier sessions never transitioned them.
            guard let tracker = capturedTracker else {
                throw RPCError.applicationError("Issue tracker not ready")
            }
            let attempted = await tracker.resyncJira()
            return ["attempted": .int(attempted)]
        },

        "list-worktrees": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            let wts = await MainActor.run { capturedAppState.worktrees(for: id) }
            let items: [JSONValue] = wts.map { wt in
                .object(["id": .string(wt.id.uuidString), "repo": .string(wt.repoName), "path": .string(wt.worktreePath),
                         "branch": .string(wt.branch), "primary": .bool(wt.isPrimary)])
            }
            return ["worktrees": .array(items)]
        },
    ]
    return handlers
}
