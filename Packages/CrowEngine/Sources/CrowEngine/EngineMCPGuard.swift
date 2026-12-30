import CrowCore
import CrowIPC
import Foundation

/// crowd's side of the ADR 0019 "session writes over MCP" guards (CROW-1561),
/// built for `sessions:prompt` (CROW-1562), used by `sessions:status`
/// (CROW-1564) and meant for `sessions:spawn` (#1563) too.
///
/// An RPC enters its MCP mode when its params carry `mcp_origin`
/// (``MCPWriteOrigin``), which only the MCP tool layer sets. Every guard then
/// runs here, in crowd, so `crow mcp serve` and `POST /mcp` meet the same
/// checks, and the agent-pane check sits next to the paste. The pure pieces
/// (marker, text rules, audit format, rate limiter, pane check) live in
/// `CrowIPC/MCP/MCPWriteGuard.swift`; this file applies them to `AppState`.
@MainActor
public enum EngineMCPGuard {

    /// A guarded call crowd refused. The message reaches the MCP client as the
    /// tool's error text, and the audit line as its outcome.
    struct Refusal: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The checks every guarded write into an existing session makes, in this
    /// order: the rate limit admits the call, the session exists, and the
    /// operator hasn't blocked the session from MCP writes (3d). The limit
    /// comes first so every call that reaches here counts, refused or not,
    /// including one naming a session that doesn't exist: a client looping on
    /// a refusal, or on made-up ids, still runs out of budget.
    static func admit(
        origin: MCPWriteOrigin,
        scope: MCPScope,
        sessionID: UUID,
        appState: AppState,
        limiter: MCPRateLimiter
    ) throws -> Session {
        if let limited = limiter.admit(caller: origin.caller, scope: scope, sessionID: sessionID) {
            throw Refusal(message: limited)
        }
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else {
            throw Refusal(message: "Session not found")
        }
        if session.mcpWritesBlocked {
            throw Refusal(message:
                "The operator has blocked MCP writes to this session (\(session.name)). They can unblock it in Crow.")
        }
        return session
    }

    /// The session's agent terminal and its agent state, or why text can't go
    /// into it: the agent, not a shell, must own the pane (decision 2).
    static func agentPane(
        session: Session,
        appState: AppState,
        paneCommands: [UUID: String]?,
        allowWaiting: Bool
    ) throws -> (terminal: SessionTerminal, state: AgentReadinessState) {
        let terminal = AgentStateReport.agentTerminal(for: session, appState: appState)
        let state = AgentReadiness.state(
            AgentStateReport.inputs(for: session, appState: appState, paneCommands: paneCommands))
        let paneCommand = terminal.flatMap { paneCommands?[$0.id] }
        if let refusal = MCPAgentPaneCheck.refusal(
            state: state, paneCommand: paneCommand, allowWaiting: allowWaiting) {
            throw Refusal(message: refusal)
        }
        // The check above returns a refusal for a nil state, and a session
        // with an agent state has an agent terminal.
        guard let terminal, let state else { throw Refusal(message: "This session has no agent terminal.") }
        return (terminal, state)
    }

    /// Why a paste into the session's agent pane must not happen now, or nil:
    /// the operator's opt-out and the agent-pane check, read fresh. For a
    /// guarded write that pastes well after ``admit`` ran (`answer_question`'s
    /// fallback, CROW-1562). It spends no rate limit: the call already did.
    static func pasteRefusal(
        sessionID: UUID, appState: AppState, paneCommands: [UUID: String]?
    ) -> String? {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else {
            return "The session is gone."
        }
        if session.mcpWritesBlocked {
            return "The operator has blocked MCP writes to this session (\(session.name))."
        }
        do {
            _ = try agentPane(session: session, appState: appState, paneCommands: paneCommands, allowWaiting: true)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Write the audit line (3a). One per call that reaches crowd.
    nonisolated static func audit(
        _ origin: MCPWriteOrigin,
        sessionID: UUID?,
        text: String?,
        outcome: String,
        extra: [(String, String)] = []
    ) {
        CrowLog.info(MCPAuditLine.format(
            origin: origin, sessionID: sessionID, text: text, outcome: outcome, extra: extra))
    }

    /// The audit outcome for an error a guarded call threw.
    nonisolated static func refusedOutcome(_ error: Error) -> String {
        "refused: " + error.localizedDescription
    }

    // MARK: - send_prompt

    /// `send` in its MCP mode (`send_prompt`).
    ///
    /// Differs from a local `send` in every way decision 2 lists: it takes no
    /// terminal id and resolves the agent terminal itself; it never rewrites
    /// `\n`/`\t` escapes and never treats the text as an agent launch (no hook
    /// writes, no `export … &&` prefix); it refuses unless the agent owns the
    /// pane; and it presses the one Enter itself after the marked text. The
    /// text may span lines (crow#1792): it goes in as one bracketed paste, so
    /// its newlines are text in the composer, not Enters.
    ///
    /// An SDK session (crow#1623) has no pane: the marked text goes to its
    /// runtime as one message that steers a running turn, with the same
    /// guards, refused while its runner isn't attached and while its agent
    /// waits on an approval or question.
    static func sendPrompt(
        origin: MCPWriteOrigin,
        params: [String: JSONValue],
        appState: AppState,
        limiter: MCPRateLimiter,
        paneCommands: @MainActor () -> [UUID: String]?,
        deliverText: @MainActor (SessionTerminal, String) throws -> Void,
        router: AgentInputRouter
    ) async throws -> [String: JSONValue] {
        let sessionID = (params["session_id"]?.stringValue).flatMap(UUID.init(uuidString:))
        // The tool layer already normalized it; a caller that reached `send`'s
        // MCP mode some other way gets the same rules (crow#1792).
        let text = (params["text"]?.stringValue).map(MCPPromptText.normalized)
        do {
            guard let sessionID, let text else {
                throw RPCError.invalidParams("session_id and text required")
            }
            if params["terminal_id"].map({ $0 != .null }) == true {
                throw Refusal(message: "send_prompt reaches only the session's agent terminal; terminal_id isn't accepted")
            }
            if let problem = MCPPromptText.problem(text) { throw Refusal(message: problem) }
            // 3e: the primary Manager is the shared one the operator and
            // auto-respond type into.
            if sessionID == AppState.managerSessionID {
                throw Refusal(message: "send_prompt can't target the primary Manager.")
            }
            let session = try admit(
                origin: origin, scope: .sessionsPrompt, sessionID: sessionID,
                appState: appState, limiter: limiter)
            if session.status == .completed || session.status == .archived {
                throw Refusal(message: "The session is \(session.status.rawValue); send_prompt reaches only open sessions.")
            }
            let marker = MCPRemoteMarker.prefix(for: origin.caller)
            let agentState: String
            if session.agentRuntime == .sdk {
                try runtimeRefusal(session: session, router: router, tool: "send_prompt")
                do {
                    try await router.deliver(sessionID: sessionID, text: marker + text, mode: .steer, origin: .mcp)
                } catch {
                    throw Refusal(message: error.localizedDescription)
                }
                agentState = runtimeAgentState(session: session, appState: appState)
            } else {
                let (terminal, state) = try agentPane(
                    session: session, appState: appState, paneCommands: paneCommands(), allowWaiting: false)
                do {
                    // The trailing newline is the one Enter (`send`'s convention).
                    try deliverText(terminal, marker + text + "\n")
                } catch {
                    throw Refusal(message: "The text did not reach the terminal: \(error)")
                }
                agentState = state.rawValue
            }
            audit(origin, sessionID: sessionID, text: text, outcome: "delivered")
            return [
                "sent": .bool(true),
                "session_id": .string(sessionID.uuidString),
                "agent_state": .string(agentState),
                "marked_as": .string(marker.trimmingCharacters(in: .whitespaces)),
            ]
        } catch {
            audit(origin, sessionID: sessionID, text: text, outcome: refusedOutcome(error))
            throw error
        }
    }

    /// `approve_request` and `interrupt_session` keep `send_prompt`'s session
    /// rules (crow#1623): never the primary Manager, which the operator,
    /// work-on-issue and auto-respond all drive (ADR 0019, 3e), and never a
    /// completed or archived session.
    static func refuseClosedOrPrimary(_ session: Session, tool: String) throws {
        if session.id == AppState.managerSessionID {
            throw Refusal(message: "\(tool) can't target the primary Manager.")
        }
        if session.status == .completed || session.status == .archived {
            throw Refusal(message: "The session is \(session.status.rawValue); \(tool) reaches only open sessions.")
        }
    }

    /// Why an MCP write can't reach this SDK session's agent now: no runner is
    /// attached, or, for a new message (`answering` false), it waits on an
    /// approval or a question, which the operator or `answer_question` /
    /// `approve_request` answer first, or it is at its usage limit. A new
    /// message to a parked session (crow#1818) goes: its delivery starts the
    /// runner. An answer doesn't: a parked runner holds no request.
    static func runtimeRefusal(
        session: Session, router: AgentInputRouter, tool: String, answering: Bool = false
    ) throws {
        guard router.runnerAttached(session.id) || (!answering && router.isParked(session.id)) else {
            throw Refusal(message:
                "\(tool) can't reach session \(session.name): its SDK runner isn't attached. Try again once it is running.")
        }
        if !answering, !router.runnerInfo(session.id).pendingRequests.isEmpty {
            throw Refusal(message:
                "The agent is waiting on an approval or a question. Answer the question with answer_question, "
                    + "the approval with approve_request, or let the operator answer it in Crow.")
        }
        // The same refusal a terminal session's usage limit gets: the turn the
        // text starts would fail at the limit (crow#1623).
        if !answering, router.runtimeUsageLimit(sessionID: session.id) != nil {
            throw Refusal(message:
                "The agent is at its usage limit; text sent now would be lost. "
                    + "Try again after it resets (see agent_runner.usage_limit on get_session).")
        }
    }

    /// `agent_state` for an SDK session: the state crowd derives from its
    /// runtime events and runner (#1621), as `get_session` reports it.
    static func runtimeAgentState(session: Session, appState: AppState) -> String {
        AgentStateReport.runtimeStatus(for: session, appState: appState).agentState.rawValue
    }

    // MARK: - answer_question

    /// The answers' free text as the audit line hashes it: every `other`,
    /// joined. Option indices carry no text and are logged as they are.
    nonisolated static func answerAuditFields(
        _ answers: [AskUserQuestionPicker.Answer]
    ) -> (text: String, extra: [(String, String)]) {
        let text = answers.map { $0.other ?? "" }.joined(separator: "\n")
        let selected = answers.map { "[" + $0.selected.map(String.init).joined(separator: ",") + "]" }.joined()
        return (text, [("selected", selected)])
    }

    /// Mark each non-blank `other` (3b, picker path). Blank stays blank, so the
    /// marker can't turn "no free text" into free text.
    nonisolated static func marking(
        _ answers: [AskUserQuestionPicker.Answer], caller: MCPCaller
    ) -> [AskUserQuestionPicker.Answer] {
        answers.map { answer in
            guard let other = answer.other, AskUserQuestionPicker.cleanedOther(other) != nil else { return answer }
            return AskUserQuestionPicker.Answer(
                selected: answer.selected, other: MCPRemoteMarker.mark(other, caller: caller))
        }
    }

    // MARK: - set_session_status

    /// What `set_session_status` may set (ADR 0019, CROW-1561 decision 2).
    /// `completed` and `archived` are what the retention reaper deletes, so
    /// setting one over MCP would schedule a deletion nobody can take back.
    nonisolated static let mcpSettableStatuses: Set<SessionStatus> = [.active, .paused, .inReview]

    /// `set-status` or `mark-in-review` in its MCP mode (`set_session_status`,
    /// CROW-1564).
    ///
    /// Runs the guards, then `apply`, which is the RPC's ordinary write, and
    /// writes one audit line either way. The guards: the session id and status
    /// are well formed and the status is `active`, `paused` or `inReview`
    /// (`mark-in-review` always means `inReview`); the target isn't a Manager,
    /// the primary or any other, since a Manager has no board status; and
    /// ``admit``'s checks (the session exists and the operator hasn't blocked it
    /// from MCP writes). `sessions:status` has no rate limit, so ``admit``
    /// spends nothing. Everything `apply` throws (a provider that couldn't move
    /// the ticket, say) is audited as a refusal and reaches the caller as is.
    public nonisolated static func setSessionStatus(
        origin: MCPWriteOrigin,
        rpc: String,
        params: [String: JSONValue],
        appState: AppState,
        limiter: MCPRateLimiter = .shared,
        apply: @Sendable (UUID, SessionStatus) async throws -> [String: JSONValue]
    ) async throws -> [String: JSONValue] {
        let sessionID = (params["session_id"]?.stringValue).flatMap(UUID.init(uuidString:))
        let rawStatus = rpc == "mark-in-review" ? SessionStatus.inReview.rawValue : params["status"]?.stringValue
        var extra: [(String, String)] = [("rpc", rpc), ("status", rawStatus ?? "-")]
        do {
            guard let sessionID else { throw RPCError.invalidParams("session_id required") }
            guard let rawStatus, let status = SessionStatus(rawValue: rawStatus) else {
                throw RPCError.invalidParams("status must be active, paused or inReview")
            }
            guard mcpSettableStatuses.contains(status) else {
                throw Refusal(message:
                    "set_session_status can't set \(status.rawValue): Crow deletes \(status.rawValue) sessions "
                        + "after the retention period, so only the operator sets it.")
            }
            if sessionID == AppState.managerSessionID {
                throw Refusal(message: "set_session_status can't change the primary Manager.")
            }
            try await MainActor.run {
                let session = try admit(
                    origin: origin, scope: .sessionsStatus, sessionID: sessionID,
                    appState: appState, limiter: limiter)
                if session.isManager {
                    throw Refusal(message:
                        "set_session_status can't change a Manager session (\(session.name)): Managers have no board status.")
                }
            }
            let result = try await apply(sessionID, status)
            if result["warning"] != nil { extra.append(("ticket", "not moved")) }
            audit(origin, sessionID: sessionID, text: nil, outcome: "applied", extra: extra)
            return result
        } catch {
            audit(origin, sessionID: sessionID, text: nil, outcome: refusedOutcome(error), extra: extra)
            throw error
        }
    }
}

// MARK: - retry_auto_merge

extension EngineMCPGuard {
    /// `retry-auto-merge` in its MCP mode (`retry_auto_merge`, CROW-1793).
    ///
    /// The `sessions:status` guards, as `set_session_status` has them: one
    /// audit line either way, ``admit``'s checks (the session exists and the
    /// operator hasn't blocked it from MCP writes; the scope has no rate
    /// limit), and never a Manager. `apply` is the RPC's ordinary body, which
    /// refuses a review session, a session with no PR, and a PR Crow is
    /// mid-attempt on.
    ///
    /// No agent runs and no text reaches one. What the call can do is give the
    /// watcher a second look at a PR its operator already labeled
    /// `crow:merge`: every gate runs again on a fresh fetch, so it merges only
    /// what the watcher would have merged had it not latched.
    public nonisolated static func retryAutoMerge(
        origin: MCPWriteOrigin,
        params: [String: JSONValue],
        appState: AppState,
        limiter: MCPRateLimiter = .shared,
        apply: @Sendable (UUID) async throws -> [String: JSONValue]
    ) async throws -> [String: JSONValue] {
        let sessionID = (params["session_id"]?.stringValue).flatMap(UUID.init(uuidString:))
        var extra: [(String, String)] = [("rpc", "retry-auto-merge")]
        do {
            guard let sessionID else { throw RPCError.invalidParams("session_id required") }
            if sessionID == AppState.managerSessionID {
                throw Refusal(message: "retry_auto_merge can't target the primary Manager: over MCP it is for work sessions.")
            }
            try await MainActor.run {
                let session = try admit(
                    origin: origin, scope: .sessionsStatus, sessionID: sessionID,
                    appState: appState, limiter: limiter)
                if session.isManager {
                    throw Refusal(message:
                        "retry_auto_merge can't target a Manager session (\(session.name)): over MCP it is for work sessions.")
                }
            }
            let result = try await apply(sessionID)
            extra.append(("dispatch", result["dispatch"]?.stringValue ?? "-"))
            audit(origin, sessionID: sessionID, text: nil, outcome: "applied", extra: extra)
            return result
        } catch {
            audit(origin, sessionID: sessionID, text: nil, outcome: refusedOutcome(error), extra: extra)
            throw error
        }
    }
}

// MARK: - set_merge_setting

extension EngineMCPGuard {
    /// `set-autonomy` in its MCP mode (`set_merge_setting`, `sessions:merge`).
    ///
    /// One audit line either way, ``admit``'s checks with the scope's own rate
    /// limit, only open sessions, and never the primary Manager. Another
    /// Manager passes: it has a setting while a PR is linked (crow#2089), and
    /// `apply`, the RPC's ordinary body, refuses one without, and a review.
    ///
    /// `apply` gets the calling session, which only a stdio caller has, so a
    /// session can't loosen its own setting this way either. It comes from the
    /// transport: a `from_session` param is never read.
    public nonisolated static func setMergeSetting(
        origin: MCPWriteOrigin,
        params: [String: JSONValue],
        appState: AppState,
        limiter: MCPRateLimiter = .shared,
        apply: @Sendable (_ session: UUID, _ to: SessionAutonomy, _ caller: UUID?) async throws -> [String: JSONValue]
    ) async throws -> [String: JSONValue] {
        let sessionID = (params["session_id"]?.stringValue).flatMap(UUID.init(uuidString:))
        let rawSetting = params["autonomy"]?.stringValue
        var extra: [(String, String)] = [("rpc", "set-autonomy"), ("setting", rawSetting ?? "-")]
        do {
            guard let sessionID else { throw RPCError.invalidParams("session_id required") }
            guard let setting = rawSetting.flatMap(SessionAutonomy.init(rawValue:)) else {
                throw RPCError.invalidParams("setting must be ship, ask or hold")
            }
            let (prURL, asked) = try await MainActor.run { () throws -> (String?, Bool) in
                let session = try admit(
                    origin: origin, scope: .sessionsMerge, sessionID: sessionID,
                    appState: appState, limiter: limiter)
                try refuseClosedOrPrimary(session, tool: "set_merge_setting")
                let prURL = appState.links(for: sessionID).first { $0.linkType == .pr }?.url
                if let wanted = params["pr_url"]?.stringValue, !samePR(wanted, prURL) {
                    throw Refusal(message: prURL.map { "This session's PR is \($0), not \(wanted). Nothing changed." }
                        ?? "This session has no PR linked, so it isn't \(wanted). Nothing changed.")
                }
                return (prURL, appState.mergeAsks[sessionID].map { $0.prURL == prURL } ?? false)
            }
            if let prURL { extra.append(("url", prURL)) }
            var result = try await apply(sessionID, setting, origin.caller.sessionID)
            result["pr_url"] = prURL.map { .string($0) } ?? .null
            result["answered_merge_ask"] = .bool(asked && setting != .ask)
            if let before = result["previous_autonomy"]?.stringValue { extra.append(("was", before)) }
            audit(origin, sessionID: sessionID, text: nil, outcome: "applied", extra: extra)
            return result
        } catch {
            audit(origin, sessionID: sessionID, text: nil, outcome: refusedOutcome(error), extra: extra)
            throw error
        }
    }

    /// Whether two URLs name one PR: case, a trailing `/`, a tab such as
    /// `/files`, a query and a fragment don't count.
    nonisolated static func samePR(_ a: String, _ b: String?) -> Bool {
        func key(_ raw: String) -> String {
            if let url = try? MCPSpawnURL.parse(raw, expecting: .pullRequest) { return url.canonical.lowercased() }
            var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            while text.hasSuffix("/") { text.removeLast() }
            return text
        }
        return b.map { key(a) == key($0) } ?? false
    }
}
