import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// Ticket / review board reads and actions.
///
/// Extracted from `makeCommandRouter`'s dictionary literal (CROW-1134).
func makeBoardHandlers(
    appState: AppState,
    tracker: IssueTracker?,
    sessionService: SessionService?,
    reviewSerializer: ReviewKickoffSerializer,
    devRoot: String,
    dispatcher: DeterministicDispatcher? = nil,
    sdkHost: @escaping @Sendable () async -> AgentRuntimeStatus? = { nil }
) -> [String: CommandRouter.Handler] {
    // The explicit annotation is load-bearing, not decoration: a large
    // dictionary of closures without a contextual type blows Swift's
    // type-checker solver budget (CROW-1134).
    let handlers: [String: CommandRouter.Handler] = [
        // Board reads. When the daemon owns the tracker (CROW-581 M-C) they
        // answer locally off `appState` — populated by the daemon's own
        // IssueTracker — so the boards work with the app down.
        // Without that service (tests, stripped builds) they fall back to
        // forwarding to the app / an empty board, like get-pr-status. NOTE: while
        // both the app and daemon run, each polls its providers → transient
        // double-polling until the app becomes a pure client (Milestone F).
        "list-tickets": { _ in
            if tracker != nil {
                // A failed deterministic dispatch shows on its row (crow#1806).
                let failures = await dispatcher?.failureNotes() ?? [:]
                return await MainActor.run {
                    let fmt = ISO8601DateFormatter()
                    let issues: [JSONValue] = appState.filteredAssignedIssues.map { issue in
                        let status = issue.projectStatus == .unknown ? TicketStatus.backlog : issue.projectStatus
                        let linked = appState.linkedSession(for: issue)
                        let row: [String: JSONValue] = [
                            "id": .string(issue.id),
                            "number": .int(issue.number),
                            "title": .string(issue.title),
                            "state": .string(issue.state),
                            "url": .string(issue.url),
                            "repo": .string(issue.repo),
                            "provider": .string(issue.provider.rawValue),
                            "pr_number": issue.prNumber.map { .int($0) } ?? .null,
                            "pr_url": issue.prURL.map { .string($0) } ?? .null,
                            "updated_at": issue.updatedAt.map { .string(fmt.string(from: $0)) } ?? .null,
                            "project_status": .string(status.rawValue),
                            "labels": .array(issue.labels.map { .object(["name": .string($0.name), "color": $0.color.map { .string($0) } ?? .null]) }),
                            // Richer board detail (#751) — all optional/back-compatible.
                            "body": issue.body.map { .string($0) } ?? .null,
                            "author": issue.author.map { .string($0) } ?? .null,
                            "created_at": issue.createdAt.map { .string(fmt.string(from: $0)) } ?? .null,
                            "comments_count": issue.commentsCount.map { .int($0) } ?? .null,
                            "pr_state": issue.prState.map { .string($0) } ?? .null,
                            "checks": issue.checksState.map { .object(["state": .string($0), "failed": .array((issue.failedCheckNames ?? []).map { .string($0) })]) } ?? .null,
                            "linked_session_id": linked.map { .string($0.id.uuidString) } ?? .null,
                            "linked_session_is_explore": linked.map { .bool($0.isExplore) } ?? .null,
                        ]
                        var extra = ticketEpicFields(issue)
                        extra["dispatch_error"] = linked == nil
                            ? failures[DeterministicDispatcher.key(issue.url)].map { .object($0.json) } ?? .null
                            : .null
                        return .object(row.merging(extra) { current, _ in current })
                    }
                    var counts: [String: JSONValue] = [:]
                    for status in TicketStatus.pipelineStatuses {
                        counts[status.rawValue] = .int(appState.issueCount(for: status))
                    }
                    counts["All"] = .int(appState.filteredAssignedIssues.count)
                    return [
                        "issues": .array(issues),
                        "counts": .object(counts),
                        "done_last_24h": .int(appState.doneIssuesLast24h),
                        "loading": .bool(appState.isLoadingIssues),
                    ]
                }
            }
            let empty: [String: JSONValue] = [
                "issues": .array([]), "counts": .object([:]),
                "done_last_24h": .int(0), "loading": .bool(false),
            ]
            return empty
        },
        "list-reviews": { _ in
            if tracker != nil {
                return await MainActor.run { ReviewsPayload.build(appState: appState) }
            }
            let empty: [String: JSONValue] = ["reviews": .array([]), "loading": .bool(false), "unseen": .int(0)]
            return empty
        },

        // Board actions — forward-only (need the app's coordinators to spawn
        // workspaces). Error when the app isn't running, like quick-action.
        // Work-on-issue types `/crow-workspace <url>` (or `--explore` for an
        // exploration session, CROW-1149) into the primary Manager terminal and
        // lets that agent do the worktree/session setup. Forwarded to the app
        // when it's running; with the app down the daemon drives its OWN Manager
        // window directly — it registered that window, so it holds the live tmux
        // binding (no stale-index adoption). (ADR 0007; M-E2)
        "work-on-issue": { params in
            guard sessionService != nil else {
                throw DaemonRPCError.applicationError(
                    "Working on an issue requires tmux on the daemon host")
            }
            // Deterministic dispatch (crow#1804): with the flag on, the URL
            // goes to crowd's `start-work` and nothing reaches the primary.
            if deterministicDispatchEnabled(devRoot: devRoot) {
                return try await dispatchWorkOnIssue(
                    params, appState: appState, dispatcher: try requireDispatcher(dispatcher), devRoot: devRoot)
            }
            // MCP `start_work` (CROW-1563): only a tracked issue's canonical
            // URL, and only into a primary whose agent owns its pane and
            // whose operator hasn't blocked MCP writes. See
            // `EngineMCPGuard.startWork`.
            if let origin = try daemonMCPOrigin(params) {
                let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
                // A primary on the SDK runtime gets the line as a queued turn
                // through its input route (crow#1634), with the same guards.
                if let sessionService, let runtime = await sessionService.agentRuntime,
                   await sessionService.isSDKManager(AppState.managerSessionID) {
                    return try await EngineMCPGuard.startWorkOnRuntime(
                        origin: origin, params: params, config: config, appState: appState,
                        limiter: .shared, router: AgentInputRouter(appState: appState, runtime: runtime))
                }
                return try await MainActor.run {
                    // Read next to the paste, as `send_prompt` does (CROW-1562).
                    // Delivery defaults to `TerminalRouter.deliver`, which
                    // throws when tmux doesn't take the line, so the client
                    // and the audit never get a false `typed`.
                    try EngineMCPGuard.startWork(
                        origin: origin, params: params, config: config, appState: appState,
                        limiter: .shared, paneCommands: TerminalRouter.paneCurrentCommands())
                }
            }
            guard let url = params["url"]?.stringValue, !url.isEmpty else {
                throw DaemonRPCError.invalidParams("url required")
            }
            guard isSafeIssueURL(url) else {
                throw DaemonRPCError.invalidParams("url must be a well-formed http(s) URL with no control characters")
            }
            let explore = params["explore"]?.boolValue == true
            return try await sendToPrimaryManager(
                workspaceLaunchCommand(urls: [url], explore: explore), appState: appState,
                sessionService: sessionService)
        },
        // Batch counterpart of work-on-issue (#752): types ONE
        // `/crow-batch-workspace <url1> <url2> …` line, so the Manager runs the
        // parallel batch skill once instead of N sequential `/crow-workspace`
        // submissions. Single-line by construction — TerminalRouter turns
        // newlines into Enter presses, so an embedded newline would split the
        // prompt (cf. #161). Unsafe URLs are dropped and reported back in
        // `rejected` rather than failing the whole batch, so one bad ticket
        // can't block the rest.
        "batch-work-on-issues": { params in
            guard sessionService != nil else {
                throw DaemonRPCError.applicationError(
                    "Working on an issue requires tmux on the daemon host")
            }
            guard let arr = params["urls"]?.arrayValue, !arr.isEmpty else {
                throw DaemonRPCError.invalidParams("urls array required")
            }
            var valid: [String] = []
            var rejected: [String] = []
            for value in arr {
                let url = value.stringValue ?? ""
                if isSafeIssueURL(url) {
                    if !valid.contains(url) { valid.append(url) }
                } else {
                    rejected.append(url)
                }
            }
            guard !valid.isEmpty else {
                throw DaemonRPCError.invalidParams("urls must be well-formed http(s) URLs with no control characters")
            }
            let explore = params["explore"]?.boolValue == true
            // Deterministic dispatch (crow#1804): each URL runs its own
            // `start-work`, in parallel up to the dispatcher's cap.
            if deterministicDispatchEnabled(devRoot: devRoot) {
                let acks = try await requireDispatcher(dispatcher).start(
                    valid.map { DispatchRequest(url: $0, explore: explore, origin: .board) })
                return batchDispatchResult(urls: valid, acks: acks, rejected: rejected)
            }
            var result = try await sendToPrimaryManager(
                workspaceLaunchCommand(urls: valid, explore: explore), appState: appState,
                sessionService: sessionService)
            result["sent"] = .int(valid.count)
            result["rejected"] = .array(rejected.map { .string($0) })
            return result
        },
        // Starting a review forwards to the app when it's running; with the app
        // down it runs on the daemon's own SessionService — cloning the PR,
        // scaffolding the review skill, and spawning a tmux window + agent
        // (ADR 0007; CROW-581, M-E2). Kickoffs are serialized so the internal
        // dedupe stays race-free. Without tmux it errors, as before.
        "start-review": { params in
            guard let sessionService else {
                throw DaemonRPCError.applicationError(
                    "Starting a review requires tmux on the daemon host")
            }
            // `terminal` or `sdk` (crow#1635); absent takes
            // `sdkRuntime.byKind.review`. An explicit `sdk` the review can't
            // run on is refused before anything is cloned.
            let runtime = try await reviewRuntimeParam(params, sessionService: sessionService, devRoot: devRoot, sdkHost: sdkHost)
            let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
            let origin = try daemonMCPOrigin(params)
            // The session that asked (crow#1820): the stdio caller's over MCP,
            // `from_session` from `crow start-review`. Resolved now, so it
            // names a session that exists when the review is asked for.
            let caller = EngineMCPGuard.lineageCaller(origin: origin, params: params)
            // Who asked decides what the round may do (crow#1916): a work,
            // review or job session's agent is not the operator, so the
            // growth stop's baseline stays where it is.
            let (parent, kickoffOrigin) = await MainActor.run {
                (SessionLineage.parent(of: caller, sessions: appState.sessions, config: config),
                 ReviewKickoffOrigin.forCaller(caller, sessions: appState.sessions))
            }
            // The serializer hands back only the id, so the reason a kickoff
            // started nothing rides beside it (crow#1863).
            let failure = KickoffFailureBox()
            // MCP `start_review` (CROW-1563): only a tracked GitHub pull
            // request, by its canonical URL. See `EngineMCPGuard.startReview`.
            // An agent asking is not the operator, so the round leaves
            // the growth stop's baseline alone (crow#1816).
            if let origin {
                return try await EngineMCPGuard.startReview(
                    origin: origin, params: params, config: config, limiter: .shared,
                    refusal: { failure.value }
                ) { url in
                    let task = await reviewSerializer.enqueue(url: url) {
                        switch await sessionService.startReviewSession(
                            prURL: url, selectAfterCreate: false, runtime: runtime, origin: .mcp,
                            parentSessionID: parent) {
                        case .success(let id): return id
                        case .failure(let reason):
                            if reason.isSelfReviewRefusal { failure.set(reason) }
                            return nil
                        }
                    }
                    return await task.value
                }
            }
            guard let url = params["url"]?.stringValue, !url.isEmpty else {
                throw DaemonRPCError.invalidParams("url required")
            }
            let task = await reviewSerializer.enqueue(url: url) {
                switch await sessionService.startReviewSession(
                    prURL: url, selectAfterCreate: false, runtime: runtime, origin: kickoffOrigin,
                    parentSessionID: parent) {
                case .success(let id): return id
                case .failure(let reason):
                    failure.set(reason)
                    return nil
                }
            }
            guard let id = await task.value else {
                throw DaemonRPCError.applicationError(
                    ReviewKickoffFailure.message(prURL: url, failure: failure.value))
            }
            return ["session_id": .string(id.uuidString)]
        },
        // Batch counterpart of start-review (CROW-865), backing the Reviews
        // board's "Start Review (N)". Unlike batch-work-on-issues this types
        // nothing at the Manager — it enqueues N kickoffs on the same
        // serializer, so the dedupe stays race-free (the old desktop
        // `onBatchStartReview` fanned out in parallel and did race, #212/#266).
        //
        // The enqueued tasks are deliberately NOT awaited: each one clones a PR
        // and spawns a tmux window, far past the web client's 10s rpc timeout,
        // and they run one at a time. So this acks as soon as the work is
        // queued and the new sessions surface via the sidebar poll — the same
        // "let it show up" contract `spawnAction` already relies on.
        //
        // Unsafe urls are dropped and reported in `rejected` rather than
        // failing the whole batch, so one bad PR can't block the rest.
        "batch-start-review": { params in
            guard let sessionService else {
                throw DaemonRPCError.applicationError(
                    "Starting a review requires tmux on the daemon host")
            }
            guard let arr = params["urls"]?.arrayValue, !arr.isEmpty else {
                throw DaemonRPCError.invalidParams("urls array required")
            }
            var valid: [String] = []
            var rejected: [String] = []
            for value in arr {
                let url = value.stringValue ?? ""
                if isSafeIssueURL(url) {
                    if !valid.contains(url) { valid.append(url) }
                } else {
                    rejected.append(url)
                }
            }
            guard !valid.isEmpty else {
                throw DaemonRPCError.invalidParams("urls must be well-formed http(s) URLs with no control characters")
            }
            // One runtime for the batch (crow#1635), checked before any kickoff.
            let runtime = try await reviewRuntimeParam(params, sessionService: sessionService, devRoot: devRoot, sdkHost: sdkHost)
            for url in valid {
                _ = await reviewSerializer.enqueue(url: url) {
                    await sessionService.createReviewSession(prURL: url, selectAfterCreate: false, runtime: runtime)
                }
            }
            return [
                "ok": .bool(true),
                "started": .int(valid.count),
                "rejected": .array(rejected.map { .string($0) }),
            ]
        },
        "refresh-tickets": { params in
            if let tracker {
                await tracker.refresh()
                return ["ok": .bool(true)]
            }
            throw DaemonRPCError.applicationError("Refreshing tickets requires a provider-configured daemon")
        },
    ]
    return handlers
}

/// The `runtime` param of `start-review` and `batch-start-review` (crow#1635):
/// `terminal`, `sdk`, or absent (the review default, `sdkRuntime.byKind.review`,
/// resolved at kickoff). An explicit `sdk` is checked now, against the flag and
/// the review agent, so a refusal reaches the caller before anything is cloned.
func reviewRuntimeParam(
    _ params: [String: JSONValue], sessionService: SessionService, devRoot: String,
    sdkHost: @Sendable () async -> AgentRuntimeStatus? = { nil }
) async throws -> AgentRuntime? {
    let requested: AgentRuntime
    switch params["runtime"] {
    case nil, .null?: return nil
    case let value?:
        guard let raw = value.stringValue, let runtime = AgentRuntime(rawValue: raw) else {
            throw DaemonRPCError.invalidParams("runtime must be terminal or sdk")
        }
        requested = runtime
    }
    let settings = ConfigStore.loadConfig(devRoot: devRoot)?.sdkRuntime ?? SDKRuntimeSettings()
    // Whether this host can start the review agent on the SDK: asked only
    // of an agent the check holds back (crow#1875: Codex).
    let host = requested == .sdk ? await sdkHost() : nil
    return try await MainActor.run {
        do {
            return try sessionService.reviewRuntime(requested: requested, settings: settings, host: host)
        } catch {
            throw DaemonRPCError.applicationError(error.localizedDescription)
        }
    }
}

/// A ticket's epic fields on the `list-tickets` payload (CROW-1609): its epic
/// (`parent_*`), that epic's state (`parent_state`, CROW-1721) and progress
/// over all of its sub-issues, and its own
/// sub-issues and `is_epic` when it is an epic itself. Kept out of the row
/// literal, which is already near the type-checker's budget (CROW-1134).
func ticketEpicFields(_ issue: AssignedIssue) -> [String: JSONValue] {
    func progress(_ value: SubIssueProgress?) -> JSONValue {
        guard let value else { return .null }
        return .object(["done": .int(value.completed), "total": .int(value.total)])
    }
    func string(_ value: String?) -> JSONValue {
        value.map { .string($0) } ?? .null
    }
    return [
        "parent_key": string(issue.parentKey),
        "parent_summary": string(issue.parentSummary),
        "parent_url": string(issue.parentURL),
        "parent_state": string(issue.parentState),
        "parent_progress": progress(issue.parentProgress),
        "sub_issues": progress(issue.subIssueProgress),
        "is_epic": .bool(issue.isEpic),
    ]
}

/// `work-on-issue` while deterministic dispatch is on (crow#1804). An MCP
/// call keeps `start_work`'s budget, URL rules and audit
/// (``EngineMCPGuard/startWorkDispatched(origin:params:config:appState:limiter:dispatch:)``);
/// a local one gets the board's URL check. Either way the answer comes once
/// the dispatch is started: `status` is `dispatched` or `already_dispatching`,
/// and the setup's own result goes to `crowd-automation.log`.
func dispatchWorkOnIssue(
    _ params: [String: JSONValue], appState: AppState, dispatcher: DeterministicDispatcher, devRoot: String
) async throws -> [String: JSONValue] {
    if let origin = try daemonMCPOrigin(params) {
        let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
        // A Corveil dispatch run names the workspace it was approved for
        // (crow#1824): `start-work` sets the ticket up there or nowhere.
        let pinned = params["workspace"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        return try await EngineMCPGuard.startWorkDispatched(
            origin: origin, params: params, config: config, appState: appState, limiter: .shared
        ) { url, explore in
            await dispatcher.start([
                DispatchRequest(url: url, explore: explore, origin: .mcp, workspace: pinned),
            ]).first ?? .dispatched
        }
    }
    guard let url = params["url"]?.stringValue, !url.isEmpty else {
        throw DaemonRPCError.invalidParams("url required")
    }
    guard isSafeIssueURL(url) else {
        throw DaemonRPCError.invalidParams("url must be a well-formed http(s) URL with no control characters")
    }
    let explore = params["explore"]?.boolValue == true
    let ack = await dispatcher.start([DispatchRequest(url: url, explore: explore, origin: .board)]).first ?? .dispatched
    return [
        "ok": .bool(true), "route": .string("start-work"), "url": .string(url),
        "explore": .bool(explore), "status": .string(ack.rawValue),
    ]
}

/// `batch-work-on-issues`' answer while deterministic dispatch is on: one
/// `results` row per accepted URL, plus the `sent` / `rejected` keys the board
/// already reads.
func batchDispatchResult(urls: [String], acks: [DispatchAck], rejected: [String]) -> [String: JSONValue] {
    let results: [JSONValue] = zip(urls, acks).map { url, ack in
        .object(["url": .string(url), "status": .string(ack.rawValue)])
    }
    return [
        "ok": .bool(true),
        "route": .string("start-work"),
        "results": .array(results),
        "sent": .int(acks.filter { $0 == .dispatched }.count),
        "rejected": .array(rejected.map { .string($0) }),
    ]
}

/// Hand a `/crow-workspace` line to the primary Manager: typed into its
/// terminal, or, when it runs on the SDK, sent as one queued turn with a
/// command id through its input route (crow#1634). `route` and, for the SDK,
/// `command_id` say which.
func sendToPrimaryManager(
    _ text: String, appState: AppState, sessionService: SessionService?,
    origin: AgentInputOrigin = .workOnIssue
) async throws -> [String: JSONValue] {
    let managerID = AppState.managerSessionID
    if let sessionService, await sessionService.isSDKManager(managerID) {
        do {
            let receipt = try await sessionService.deliverToSDKManager(
                sessionID: managerID, text: text, origin: origin)
            return receipt.json.merging(["ok": .bool(true)]) { $1 }
        } catch {
            throw DaemonRPCError.applicationError(error.localizedDescription)
        }
    }
    return try await MainActor.run {
        guard let managerTerminal = appState.terminals[managerID]?.first else {
            throw DaemonRPCError.applicationError("The Manager is still starting — try again in a moment")
        }
        TerminalRouter.send(managerTerminal, text: text)
        return ["ok": .bool(true), "route": .string("terminal")]
    }
}

/// The reason a serialized review kickoff started nothing (crow#1863). Set by
/// the kickoff, read once its task has finished. Nil when the kickoff timed
/// out, which `ReviewKickoffSerializer` logs itself.
private final class KickoffFailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ReviewKickoffFailure?

    var value: ReviewKickoffFailure? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func set(_ failure: ReviewKickoffFailure) {
        lock.lock(); defer { lock.unlock() }
        stored = failure
    }
}
