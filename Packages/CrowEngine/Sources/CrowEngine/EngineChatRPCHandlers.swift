import CrowCore
import CrowIPC
import Foundation

/// The web Chat view's RPCs:
///
/// - `get-session-transcript` — the session's agent transcript reduced to chat
///   events (`ChatTranscript`), tailed by byte cursor, plus context usage.
/// - `list-chat-commands` — the composer's `/` menu (`ChatCommandCatalog`).
///
/// - `answer-question` — the Chat question card's answers to a Claude
///   `AskUserQuestion`, typed into the TUI picker (`AskUserQuestionDriver`).
///
/// The first two are read-only. For a terminal session input still goes
/// through the terminal: `send` for messages, and `answer-question` only
/// presses keys in the picker that is already waiting (or, as a fallback,
/// dismisses it and sends a message). An SDK session's question is a pending
/// request, answered as data through its runtime (crow#1623).
///
/// `paneCommands` feeds `agent_state` when a `get-session-transcript` caller
/// asks for it (MCP's `get_session_activity`, CROW-1559); tests pass a stub so
/// nothing reads the live tmux server.
@MainActor
func makeEngineChatHandlers(
    appState: AppState, questionIO: AskUserQuestionDriver.IO = .live,
    transcriptRoots: HarnessTranscriptLocator.Roots = .live,
    paneCommands: @escaping @MainActor @Sendable () -> [UUID: String]? = { TerminalRouter.paneCurrentCommands() },
    mcpRateLimiter: MCPRateLimiter = .shared,
    // crow#1623: an SDK session's question is answered as data through its
    // runtime. Nil builds one with no runtime (the app, tests of the picker).
    inputRouter: AgentInputRouter? = nil,
    // crow#1684: the folder an SDK Manager's runner runs in
    // (`SessionService.managerRuntimeCwd`), for its `/` menu.
    managerRuntimeFolder: @escaping @MainActor @Sendable (Session) -> String? = { _ in nil }
) -> [String: CommandRouter.Handler] {
    let capturedAppState = appState
    let router = inputRouter ?? AgentInputRouter(appState: appState, runtime: nil)

    /// The Chat card's answer path, shared by the local and MCP callers.
    /// `fallbackPrefix` goes in front of the whole fallback message, and
    /// `fallbackCheck` can stop the fallback (``AskUserQuestionDriver/answer``).
    @Sendable func answerQuestion(
        id: UUID, toolID: String, answers: [AskUserQuestionPicker.Answer], fallbackPrefix: String,
        fallbackCheck: (@MainActor @Sendable () -> String?)? = nil
    ) async throws -> [String: JSONValue] {
        let ctx = try await MainActor.run { try chatContext(capturedAppState, id) }
        guard ctx.kind == .claudeCode else {
            throw RPCError.applicationError("Only Claude sessions ask questions this way.")
        }
        guard let terminalID = ctx.terminalID else {
            throw RPCError.applicationError("This session has no agent terminal.")
        }
        // The questions come from the transcript, not the client: the keys
        // are planned against what the agent actually asked. File I/O stays
        // off the MainActor (#892).
        guard let source = HarnessTranscriptLocator.chatSource(
            kind: ctx.kind, conversationID: ctx.conversationID, cwd: ctx.cwd, roots: transcriptRoots) else {
            throw RPCError.applicationError("No transcript found for this session.")
        }
        let page = try ChatTranscript.read(path: source.path, format: source.format, cursor: nil)
        if page.events.contains(where: { $0.kind == .toolResult && $0.toolID == toolID }) {
            throw RPCError.applicationError("This question was already answered.")
        }
        guard let call = page.events.last(where: { $0.kind == .toolCall && $0.toolID == toolID }),
              let questions = call.questions else {
            throw RPCError.applicationError("That question isn't in the session's transcript.")
        }
        if let problem = AskUserQuestionPicker.validate(answers, for: questions) {
            throw RPCError.invalidParams(problem)
        }
        do {
            switch try await AskUserQuestionDriver.answer(
                terminalID: terminalID, questions: questions, answers: answers,
                fallbackPrefix: fallbackPrefix, fallbackCheck: fallbackCheck, io: questionIO) {
            case .picker:
                return ["delivered": .string("picker")]
            case .fallback(let reason):
                return ["delivered": .string("fallback"), "reason": .string(reason)]
            }
        } catch let failure as AskUserQuestionDriver.Failure {
            throw RPCError.applicationError(failure.message)
        }
    }

    /// The tool id of the one question the terminal session's agent waits on,
    /// read from its transcript (`crow answer-question` without `--tool-id`).
    @Sendable func openQuestionToolID(id: UUID) async throws -> String {
        let ctx = try await MainActor.run { try chatContext(capturedAppState, id) }
        guard ctx.kind == .claudeCode else {
            throw RPCError.applicationError("Only Claude sessions ask questions this way.")
        }
        guard let source = HarnessTranscriptLocator.chatSource(
            kind: ctx.kind, conversationID: ctx.conversationID, cwd: ctx.cwd, roots: transcriptRoots) else {
            throw RPCError.applicationError("No transcript found for this session.")
        }
        let page = try ChatTranscript.read(path: source.path, format: source.format, cursor: nil)
        let answered = Set(page.events.filter { $0.kind == .toolResult }.compactMap(\.toolID))
        let open = page.events
            .filter { $0.kind == .toolCall && $0.questions != nil }
            .compactMap(\.toolID)
            .filter { !answered.contains($0) }
        switch open.count {
        case 0: throw RPCError.applicationError("The session has no open question.")
        case 1: return open[0]
        default:
            throw RPCError.applicationError(
                "The session has \(open.count) open questions (\(open.joined(separator: ", "))). Name one with tool_id.")
        }
    }

    let handlers: [String: CommandRouter.Handler] = [
        "get-session-transcript": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            let cursorParam = params["cursor"]?.intValue
            let clientPath = params["path"]?.stringValue
            // Opt-in: the Chat view polls this every few seconds and has no use
            // for it, and it costs a tmux read. MCP's get_session_activity asks,
            // so a transcripts:read caller needn't also hold sessions:read.
            let wantsAgentState = params["include_agent_state"]?.boolValue == true
            let (ctx, agentFields) = try await MainActor.run { () throws -> (ChatContext, [String: JSONValue]) in
                let ctx = try chatContext(capturedAppState, id)
                guard wantsAgentState,
                      let session = capturedAppState.sessions.first(where: { $0.id == id }) else { return (ctx, [:]) }
                // An SDK session reads no pane (#1621).
                let fields = AgentStateReport.fields(
                    for: session, appState: capturedAppState,
                    paneCommands: session.agentRuntime == .sdk ? nil : paneCommands())
                var out: [String: JSONValue] = ["agent_state": fields["agent_state"] ?? .null]
                // The runtime's own view of an SDK session: what it is doing,
                // what it waits on, and its subagents.
                out.merge(
                    AgentStateReport.transcriptRuntimeFields(for: session, appState: capturedAppState),
                    uniquingKeysWith: { _, new in new })
                return (ctx, out)
            }
            var base: [String: JSONValue] = [
                "session_id": .string(idStr),
                "agent_kind": .string(ctx.kind.rawValue),
                "terminal_id": ctx.terminalID.map { .string($0.uuidString) } ?? .null,
            ]
            base.merge(agentFields, uniquingKeysWith: { _, new in new })
            // File I/O stays off the MainActor (#892).
            guard let source = HarnessTranscriptLocator.chatSource(
                kind: ctx.kind, conversationID: ctx.conversationID, cwd: ctx.cwd, roots: transcriptRoots) else {
                let known = ctx.kind == .claudeCode || ctx.kind == .codex
                base["supported"] = .bool(known)
                base["events"] = .array([])
                base["reason"] = .string(known
                    ? "No transcript found yet for this session."
                    : "Chat view is not supported for \(ctx.kind.rawValue) yet.")
                return base
            }
            // A different file than the client was tailing (`/clear`, a resume
            // that forked the conversation): start over.
            let reset = clientPath != nil && clientPath != source.path
            let cursor = reset ? nil : cursorParam
            let page = try ChatTranscript.read(path: source.path, format: source.format, cursor: cursor)
            base["supported"] = .bool(true)
            base["path"] = .string(source.path)
            base["format"] = .string(source.format.rawValue)
            base["cursor"] = .int(page.cursor)
            base["truncated"] = .bool(page.truncated)
            base["reset"] = .bool(reset || cursor == nil)
            base["events"] = .array(page.events.map(eventJSON))
            base["usage"] = usageJSON(page.usage) ?? .null
            return base
        },

        "list-chat-commands": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            let (ctx, folder) = try await MainActor.run { () throws -> (ChatContext, String) in
                let ctx = try chatContext(capturedAppState, id)
                return (ctx, commandsFolder(capturedAppState, ctx, id, managerRuntimeFolder: managerRuntimeFolder))
            }
            // Claude Code only for now: other harnesses expand slash input differently.
            guard ctx.kind == .claudeCode else {
                return ["supported": .bool(false), "commands": .array([])]
            }
            // A review worktree's `.claude/` is the PR author's: list only the
            // operator's own skills and commands there (defense in depth — a
            // pick only inserts `/name `, which still has to be sent).
            let projectDir = (folder.isEmpty || ctx.sessionKind == .review) ? nil : folder
            // Directory walks stay off the MainActor (#892).
            let cmds = ChatCommandCatalog.discover(.live(projectDir: projectDir))
            return [
                "supported": .bool(true),
                "commands": .array(cmds.map { c in
                    .object([
                        "name": .string(c.name),
                        "description": .string(c.description),
                        "kind": .string(c.kind.rawValue),
                        "scope": .string(c.scope.rawValue),
                    ])
                }),
            ]
        },

        "answer-question": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr),
                  case .array(let rawAnswers)? = params["answers"] else {
                throw RPCError.invalidParams("session_id and answers required")
            }
            func nonEmpty(_ key: String) -> String? {
                guard let value = params[key]?.stringValue?.trimmingCharacters(in: .whitespaces),
                      !value.isEmpty else { return nil }
                return value
            }
            let givenToolID = nonEmpty("tool_id")
            let requestID = nonEmpty("request_id")
            if givenToolID != nil, requestID != nil {
                throw RPCError.invalidParams("give tool_id or request_id, not both")
            }
            var answers = try rawAnswers.map(parseQuestionAnswer)
            // MCP `answer_question` (CROW-1562): the ADR 0019 CROW-1561 guards
            // first, then the same planning and delivery as the Chat card,
            // with the free text marked as remote (3b).
            let origin: MCPWriteOrigin?
            do { origin = try MCPWriteOrigin.from(params: params) } catch {
                throw RPCError.invalidParams(error.localizedDescription)
            }
            // crow#1623: an SDK session's question is a pending request, and
            // its answers go back as data. No keys are pressed.
            if await MainActor.run(body: { router.isRuntimeSession(id) }) {
                return try await answerRuntimeQuestion(
                    sessionID: id, toolID: givenToolID, requestID: requestID, answers: answers,
                    commandID: try parseAnswerCommandID(params),
                    origin: origin, appState: capturedAppState, router: router, limiter: mcpRateLimiter)
            }
            if requestID != nil {
                throw RPCError.invalidParams("request_id is for SDK sessions; a terminal session's question is named by tool_id")
            }
            guard let origin else {
                let toolID: String
                if let givenToolID { toolID = givenToolID } else { toolID = try await openQuestionToolID(id: id) }
                return try await answerQuestion(id: id, toolID: toolID, answers: answers, fallbackPrefix: "")
            }
            guard let toolID = givenToolID else {
                throw RPCError.invalidParams("tool_id required: pending_question.tool_id from get_session_activity")
            }
            let audit = EngineMCPGuard.answerAuditFields(answers)
            do {
                try await MainActor.run {
                    let session = try EngineMCPGuard.admit(
                        origin: origin, scope: .sessionsPrompt, sessionID: id,
                        appState: capturedAppState, limiter: mcpRateLimiter)
                    _ = try EngineMCPGuard.agentPane(
                        session: session, appState: capturedAppState,
                        paneCommands: paneCommands(), allowWaiting: true)
                }
                answers = EngineMCPGuard.marking(answers, caller: origin.caller)
                // The checks above ran before the picker; the fallback pastes
                // after it, so it asks again right before it acts.
                let result = try await answerQuestion(
                    id: id, toolID: toolID, answers: answers,
                    fallbackPrefix: MCPRemoteMarker.prefix(for: origin.caller),
                    fallbackCheck: { @MainActor in
                        EngineMCPGuard.pasteRefusal(
                            sessionID: id, appState: capturedAppState, paneCommands: paneCommands())
                    })
                EngineMCPGuard.audit(
                    origin, sessionID: id, text: audit.text,
                    outcome: "delivered:" + (result["delivered"]?.stringValue ?? "?"), extra: audit.extra)
                return result
            } catch {
                EngineMCPGuard.audit(
                    origin, sessionID: id, text: audit.text,
                    outcome: EngineMCPGuard.refusedOutcome(error), extra: audit.extra)
                throw error
            }
        },
    ]

    return handlers
}

/// One entry of `answer-question`'s `answers`: `{selected: [Int], other: String?}`.
func parseQuestionAnswer(_ v: JSONValue) throws -> AskUserQuestionPicker.Answer {
    guard case .object(let o) = v else { throw RPCError.invalidParams("each answer must be an object") }
    var selected: [Int] = []
    if case .array(let items)? = o["selected"] {
        for item in items {
            guard let i = item.intValue else { throw RPCError.invalidParams("selected holds option indices") }
            selected.append(i)
        }
    }
    let other = o["other"]?.stringValue
    if let other, other.count > AskUserQuestionPicker.maxOtherChars * 2 {
        throw RPCError.invalidParams("other is too long")
    }
    return AskUserQuestionPicker.Answer(selected: selected, other: other)
}

private struct ChatContext {
    var kind: AgentKind
    var conversationID: String?
    var cwd: String
    var terminalID: UUID?
    var sessionKind: SessionKind
}

@MainActor
private func chatContext(_ appState: AppState, _ id: UUID) throws -> ChatContext {
    guard let s = appState.sessions.first(where: { $0.id == id }) else {
        throw RPCError.applicationError("Session not found")
    }
    let terms = appState.terminals(for: id)
    let agentTerm = terms.first(where: { $0.isManaged }) ?? terms.first
    let cwd = agentTerm?.cwd ?? appState.primaryWorktree(for: id)?.worktreePath ?? ""
    return ChatContext(kind: s.agentKind, conversationID: s.harnessConversationID, cwd: cwd, terminalID: agentTerm?.id,
                       sessionKind: s.kind)
}

/// The folder whose `.claude/` the `/` menu reads: the agent's. An SDK
/// session has no agent terminal, so it is its runner's folder: the worktree,
/// or a Manager's own folder (crow#1684). A Shell tab left open beside an SDK
/// agent doesn't count.
@MainActor
private func commandsFolder(
    _ appState: AppState, _ ctx: ChatContext, _ id: UUID, managerRuntimeFolder: (Session) -> String?
) -> String {
    guard let s = appState.sessions.first(where: { $0.id == id }), s.agentRuntime == .sdk else { return ctx.cwd }
    if let worktree = appState.primaryWorktree(for: id)?.worktreePath { return worktree }
    if s.isManager, let folder = managerRuntimeFolder(s) { return folder }
    return ctx.cwd
}

/// The context meter's numbers: the transcript's latest call, with the window
/// from the transcript itself (Codex) or the model table. Nil when this page
/// saw no usage — the client keeps showing its previous value.
func usageJSON(_ page: ChatUsage?) -> JSONValue? {
    guard let page else { return nil }
    var o: [String: JSONValue] = [
        "used_tokens": .int(page.usedTokens),
        "model": page.model.map { .string($0) } ?? .null,
    ]
    if let w = page.maxTokens {
        o["max_tokens"] = .int(w)
        o["max_source"] = .string("transcript")
    } else if let w = ChatContextWindow.maxTokens(model: page.model) {
        o["max_tokens"] = .int(w)
        o["max_source"] = .string("model_table")
    } else {
        o["max_tokens"] = .null
    }
    return .object(o)
}

private func eventJSON(_ e: ChatEvent) -> JSONValue {
    var o: [String: JSONValue] = [
        "kind": .string(e.kind.rawValue),
        "text": .string(e.text),
    ]
    if let v = e.toolName { o["tool_name"] = .string(v) }
    if let v = e.toolID { o["tool_id"] = .string(v) }
    if e.isError { o["is_error"] = .bool(true) }
    if let v = e.timestamp { o["ts"] = .string(v) }
    if let v = e.durationMs { o["duration_ms"] = .int(v) }
    if let qs = e.questions { o["questions"] = .array(qs.map(questionJSON)) }
    if let a = e.answers { o["answers"] = .object(a.mapValues { .string($0) }) }
    // CROW-1551: only when present, so a client that predates pastes still gets
    // a plain `text` (the prose) and nothing it doesn't know.
    if let ps = e.pastes, !ps.isEmpty {
        o["pastes"] = .array(ps.map { .object(["text": .string($0.text), "offset": .int($0.offset)]) })
        if let src = e.source { o["source"] = .string(src) }
    }
    // CROW-1576: likewise only when present, so a notice without a compaction
    // summary encodes exactly as before.
    if let v = e.compactSummary { o["compact_summary"] = .string(v) }
    if let v = e.compactID { o["compact_id"] = .string(v) }
    return .object(o)
}

private func questionJSON(_ q: ChatQuestion) -> JSONValue {
    .object([
        "question": .string(q.question),
        "header": .string(q.header),
        "multi_select": .bool(q.multiSelect),
        "options": .array(q.options.map { .object(["label": .string($0.label), "description": .string($0.description)]) }),
    ])
}
