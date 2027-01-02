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
                    let fmt = SharedISO8601.plain
                    let linkedSessions = appState.linkedSessionLookup()
                    let issues: [JSONValue] = appState.filteredAssignedIssues.map { issue in
                        let status = issue.projectStatus == .unknown ? TicketStatus.backlog : issue.projectStatus
                        let linked = linkedSessions.session(for: issue)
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
            let empty: [String: JSONValue] = [
                "reviews": .array([]), "loading": .bool(false), "loaded": .bool(false), "unseen": .int(0),
            ]
            return empty
        },

        // One ticket URL to crowd's `start-work` (crow#1804, #1988): no Manager
        // is involved. See `dispatchWorkOnIssue`.
        "work-on-issue": { params in
            guard sessionService != nil else {
                throw DaemonRPCError.applicationError(
                    "Working on an issue requires tmux on the daemon host")
            }
            return try await dispatchWorkOnIssue(
                params, appState: appState, dispatcher: try requireDispatcher(dispatcher), devRoot: devRoot)
        },
        // Batch counterpart of work-on-issue (#752): each URL runs its own
        // `start-work`, in parallel up to the dispatcher's cap. Unsafe URLs are
        // dropped and reported back in `rejected` rather than failing the
        // whole batch, so one bad ticket can't block the rest.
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
            let acks = try await requireDispatcher(dispatcher).start(
                valid.map { DispatchRequest(url: $0, explore: explore, origin: .board) })
            return batchDispatchResult(urls: valid, acks: acks, rejected: rejected)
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
            // The kickoff log tells a work, review or job session's agent
            // from the operator (crow#1916).
            let (parent, kickoffOrigin) = await MainActor.run {
                (SessionLineage.parent(of: caller, sessions: appState.sessions),
                 ReviewKickoffOrigin.forCaller(caller, sessions: appState.sessions))
            }
            // The serializer hands back only the id, so the reason a kickoff
            // started nothing rides beside it (crow#1863).
            let failure = KickoffFailureBox()
            // MCP `start_review` (CROW-1563): only a tracked GitHub pull
            // request, by its canonical URL. See `EngineMCPGuard.startReview`.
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
            let choice = try agentStartChoice(params)
            let task = await reviewSerializer.enqueue(url: url) {
                switch await sessionService.startReviewSession(
                    prURL: url, selectAfterCreate: false, runtime: runtime, origin: kickoffOrigin,
                    parentSessionID: parent, choice: choice) {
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
        // board's "Start Review (N)". It enqueues N kickoffs on the same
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

/// `work-on-issue` (crow#1804). An MCP
/// call keeps `start_work`'s budget, URL rules and audit
/// (``EngineMCPGuard/startWork(origin:params:config:appState:limiter:dispatch:)``);
/// a local one gets the board's URL check and the ``AgentStartChoice`` params.
/// So are `cascade` and `cascade_flags` (``epicCascade(_:)``).
/// The answer comes once the dispatch is started: `status` is `dispatched` or
/// `already_dispatching`, and the setup's own result goes to the dispatch log.
///
/// `wait: true` (crow#1988, local callers) answers when the setup has
/// finished instead, with what it did (``dispatchOutcomeResult(_:)``), so New
/// can open the session, or keep the text and say what failed.
func dispatchWorkOnIssue(
    _ params: [String: JSONValue], appState: AppState, dispatcher: DeterministicDispatcher, devRoot: String
) async throws -> [String: JSONValue] {
    if let origin = try daemonMCPOrigin(params) {
        let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
        // A Corveil dispatch run names the workspace it was approved for
        // (crow#1824): `start-work` sets the ticket up there or nowhere.
        let pinned = params["workspace"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        return try await EngineMCPGuard.startWork(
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
    let request = DispatchRequest(
        url: url, explore: explore, cascade: try epicCascade(params), origin: .board,
        choice: try agentStartChoice(params))
    if params["wait"]?.boolValue == true {
        guard let outcome = await dispatcher.dispatch(request) else {
            return [
                "ok": .bool(false), "route": .string("start-work"), "url": .string(url),
                "explore": .bool(explore), "status": .string(DispatchAck.alreadyDispatching.rawValue),
            ]
        }
        return dispatchOutcomeResult(outcome)
    }
    let ack = await dispatcher.start([request]).first ?? .dispatched
    return [
        "ok": .bool(true), "route": .string("start-work"), "url": .string(url),
        "explore": .bool(explore), "status": .string(ack.rawValue),
    ]
}

/// `work-on-issue --wait`'s answer: `status` is `ok`, with `session_id` and
/// `session_name`, or `error`, with `step`, `message`, and either the
/// `fallback_manager` finishing the setup (`id`, `name`) or `no_fallback_reason`.
func dispatchOutcomeResult(_ outcome: DispatchOutcome) -> [String: JSONValue] {
    var result: [String: JSONValue] = [
        "ok": .bool(outcome.ok), "route": .string("start-work"), "url": .string(outcome.request.url),
        "explore": .bool(outcome.request.explore), "status": .string(outcome.ok ? "ok" : "error"),
    ]
    if outcome.ok {
        if let id = outcome.sessionID { result["session_id"] = .string(id.uuidString) }
        if let name = outcome.sessionName { result["session_name"] = .string(name) }
        if let warning = StartWorkRunner.warningText(outcome.result) { result["warning"] = .string(warning) }
        return result
    }
    result["step"] = outcome.result["step"] ?? .string("?")
    result["message"] = outcome.result["message"] ?? .string("")
    if let manager = outcome.fallbackManager {
        result["fallback_manager"] = .object(["id": .string(manager.id.uuidString), "name": .string(manager.name)])
    }
    if let reason = outcome.noFallbackReason { result["no_fallback_reason"] = .string(reason) }
    return result
}

/// `batch-work-on-issues`' answer: one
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
