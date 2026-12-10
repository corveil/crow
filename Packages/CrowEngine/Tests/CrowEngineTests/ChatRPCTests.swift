import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowIPC
@testable import CrowEngine

/// The Chat view's RPCs through the real engine router. Session folders are
/// temp directories; nothing reads a live transcript (ADR 0012).
@Suite("Chat RPCs")
@MainActor
struct ChatRPCTests {
    private struct Fixture {
        let appState: AppState
        let router: CommandRouter
        let tmp: URL
        let service: SessionService
    }

    private func fixture() throws -> Fixture {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-chat-rpc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let appState = AppState()
        let store = JSONStore(directory: tmp)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let ctx = EngineContext(
            appState: appState, store: store, sessionService: service, issueTracker: nil,
            telemetryPort: nil, devRoot: tmp.path, hostBridge: NoopHostBridge(),
            loadConfig: { nil }, applyConfig: { _ in nil })
        // A Manager's runner folder is under this dev root, never the live one.
        service.managerDevRoot = { tmp.path }
        return Fixture(appState: appState, router: makeEngineRouter(ctx), tmp: tmp, service: service)
    }

    /// A session whose primary worktree is a temp dir holding one project skill.
    private func addSession(
        _ f: Fixture, kind: SessionKind, agent: AgentKind = .claudeCode, skill: String
    ) throws -> Session {
        let session = Session(name: "chat-\(kind.rawValue)", kind: kind, agentKind: agent)
        let dir = f.tmp.appendingPathComponent(session.id.uuidString, isDirectory: true)
        let skillDir = dir.appendingPathComponent(".claude/skills/\(skill)", isDirectory: true)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        try Data("---\ndescription: project skill\n---\n".utf8)
            .write(to: skillDir.appendingPathComponent("SKILL.md"))
        f.appState.sessions.append(session)
        f.appState.worktrees[session.id] = [
            SessionWorktree(sessionID: session.id, repoName: "repo", repoPath: dir.path,
                            worktreePath: dir.path, branch: "feature/x", isPrimary: true),
        ]
        return session
    }

    private func call(_ f: Fixture, _ method: String, _ session: Session) async -> JSONRPCResponse {
        await f.router.handle(request: JSONRPCRequest(
            id: 1, method: method, params: ["session_id": .string(session.id.uuidString)]))
    }

    private func names(_ r: JSONRPCResponse) -> [String] {
        guard case .array(let items)? = r.result?["commands"] else { return [] }
        return items.compactMap { item in
            if case .object(let o) = item, case .string(let n)? = o["name"] { return n }
            return nil
        }
    }

    @Test("list-chat-commands hides a review worktree's project skills")
    func reviewSessionsListNoProjectCommands() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let marker = "crow-test-skill-\(UUID().uuidString.prefix(8).lowercased())"
        let work = try addSession(f, kind: .work, skill: marker)
        let review = try addSession(f, kind: .review, skill: marker)

        let workNames = names(await call(f, "list-chat-commands", work))
        let reviewNames = names(await call(f, "list-chat-commands", review))
        #expect(workNames.contains(marker))
        #expect(!reviewNames.contains(marker))
        #expect(reviewNames.contains("compact"))
    }

    /// `<dir>/.claude/skills/<name>/SKILL.md`.
    private func writeSkill(_ name: String, in dir: URL) throws {
        let skillDir = dir.appendingPathComponent(".claude/skills/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        try Data("---\ndescription: project skill\n---\n".utf8).write(to: skillDir.appendingPathComponent("SKILL.md"))
    }

    @Test("list-chat-commands reads an SDK session's worktree, not a Shell tab's folder (crow#1684)")
    func sdkWorkSessionListsItsWorktree() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let marker = "crow-test-skill-\(UUID().uuidString.prefix(8).lowercased())"
        var session = try addSession(f, kind: .work, skill: marker)
        session.agentRuntime = .sdk
        f.appState.sessions[f.appState.sessions.count - 1] = session
        // A Shell tab somewhere else: the SDK agent doesn't run there.
        let elsewhere = f.tmp.appendingPathComponent("elsewhere", isDirectory: true)
        let other = "crow-test-other-\(UUID().uuidString.prefix(8).lowercased())"
        try writeSkill(other, in: elsewhere)
        f.appState.terminals[session.id] = [
            SessionTerminal(sessionID: session.id, name: "Shell", cwd: elsewhere.path),
        ]

        let listed = names(await call(f, "list-chat-commands", session))
        #expect(listed.contains(marker))
        #expect(!listed.contains(other))
    }

    @Test("list-chat-commands reads an SDK Manager's own folder (crow#1684)")
    func sdkManagersListTheirFolder() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let marker = "crow-test-skill-\(UUID().uuidString.prefix(8).lowercased())"
        // The dev root's skills, as `{devRoot}/.claude/skills` holds Crow's.
        try writeSkill(marker, in: f.tmp)
        // No worktree and no terminal: the runner's folder is all there is.
        let primary = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager, agentRuntime: .sdk)
        let extra = Session(name: "Manager 2", kind: .manager, agentRuntime: .sdk)
        f.appState.sessions.append(contentsOf: [primary, extra])

        // The primary runs at the dev root; an extra Manager under
        // `.crow/managers/<id>`, whose parents include the dev root.
        #expect(f.service.managerRuntimeCwd(extra) == ManagerIdentity.directory(devRoot: f.tmp.path, sessionID: extra.id))
        #expect(names(await call(f, "list-chat-commands", primary)).contains(marker))
        #expect(names(await call(f, "list-chat-commands", extra)).contains(marker))
    }

    @Test("list-chat-commands is Claude-only")
    func commandsAreClaudeOnly() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let codex = try addSession(f, kind: .work, agent: .codex, skill: "x")
        let r = await call(f, "list-chat-commands", codex)
        #expect(r.result?["supported"] == .bool(false))
        #expect(names(r).isEmpty)
    }

    @Test("get-session-transcript explains an unsupported harness instead of failing")
    func transcriptForUnsupportedHarness() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let cursor = try addSession(f, kind: .work, agent: .cursor, skill: "x")
        let r = await call(f, "get-session-transcript", cursor)
        #expect(r.error == nil)
        #expect(r.result?["supported"] == .bool(false))
        #expect(r.result?["events"] == .array([]))
        #expect(r.result?["driver"] == nil)
    }

    // MARK: answer-question (CROW-1512)

    /// A Claude session whose agent terminal's cwd maps to a temp projects dir
    /// holding `transcript`, plus handlers wired to `picker`.
    private func questionFixture(
        _ f: Fixture, transcript: String, picker: AskUserQuestionDriverTests.FakePicker,
        agent: AgentKind = .claudeCode,
        paneCommands: @escaping @MainActor @Sendable () -> [UUID: String]? = { nil },
        limiter: MCPRateLimiter = MCPRateLimiter()
    ) throws -> (Session, [String: CommandRouter.Handler]) {
        let session = Session(name: "ask", kind: .work, agentKind: agent)
        let cwd = f.tmp.appendingPathComponent("wt-\(session.id.uuidString)").path
        let projects = f.tmp.appendingPathComponent("projects", isDirectory: true)
        let dir = projects.appendingPathComponent(AgentLogSource.posixPathSlug(cwd), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(transcript.utf8).write(to: dir.appendingPathComponent("conv.jsonl"))
        f.appState.sessions.append(session)
        f.appState.terminals[session.id] = [
            SessionTerminal(sessionID: session.id, name: "Claude Code", cwd: cwd, isManaged: true),
        ]
        var roots = HarnessTranscriptLocator.Roots.live
        roots.claudeProjectsDir = projects.path
        return (session, makeEngineChatHandlers(
            appState: f.appState, questionIO: picker.io, transcriptRoots: roots, paneCommands: paneCommands,
            mcpRateLimiter: limiter))
    }

    private static let petCall = #"""
    {"type":"assistant","isSidechain":false,"message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_pet","name":"AskUserQuestion","input":{"questions":[{"question":"Which pet?","header":"Pet","multiSelect":false,"options":[{"label":"Cat","description":"meow"},{"label":"Dog","description":"woof"}]}]}}]}}

    """#

    private func answer(
        _ handlers: [String: CommandRouter.Handler], _ session: Session, _ answers: JSONValue,
        tool: String = "toolu_pet"
    ) async throws -> [String: JSONValue] {
        try await handlers["answer-question"]!([
            "session_id": .string(session.id.uuidString), "tool_id": .string(tool), "answers": answers,
        ])
    }

    @Test("answer-question plans the keys against the transcript's questions")
    func answerQuestionTypesIntoThePicker() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let picker = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        let (session, handlers) = try questionFixture(f, transcript: Self.petCall, picker: picker)
        let r = try await answer(handlers, session, .array([.object(["selected": .array([.int(1)])])]))
        #expect(r["delivered"] == .string("picker"))
        #expect(picker.answers == ["Which pet?": "Dog"])
    }

    @Test("answer-question refuses an answered call, a bad answer, and other harnesses")
    func answerQuestionGuards() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let answered = Self.petCall + #"""
        {"type":"user","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","content":"ok","tool_use_id":"toolu_pet"}]},"toolUseResult":{"answers":{"Which pet?":"Cat"}}}

        """#
        let picker = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        let one: JSONValue = .array([.object(["selected": .array([.int(0)])])])

        let (s1, h1) = try questionFixture(f, transcript: answered, picker: picker)
        await #expect(throws: RPCError.self) { _ = try await self.answer(h1, s1, one) }

        let (s2, h2) = try questionFixture(f, transcript: Self.petCall, picker: picker)
        await #expect(throws: RPCError.self) { _ = try await self.answer(h2, s2, .array([.object(["selected": .array([.int(5)])])])) }
        await #expect(throws: RPCError.self) { _ = try await self.answer(h2, s2, one, tool: "toolu_missing") }

        let (s3, h3) = try questionFixture(f, transcript: Self.petCall, picker: picker, agent: .codex)
        await #expect(throws: RPCError.self) { _ = try await self.answer(h3, s3, one) }
        #expect(picker.keys.isEmpty)
    }

    // MARK: answer-question: one route for both runtimes (crow#1623)

    @Test("Without tool_id, answer-question answers the one open question; request_id is SDK-only")
    func answerTheOneOpenQuestion() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let picker = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        let (session, handlers) = try questionFixture(f, transcript: Self.petCall, picker: picker)
        let one: JSONValue = .array([.object(["selected": .array([.int(1)])])])
        await #expect(throws: RPCError.self) {
            _ = try await handlers["answer-question"]!([
                "session_id": .string(session.id.uuidString), "request_id": .string("request:claude:toolu_pet"),
                "answers": one,
            ])
        }
        #expect(picker.keys.isEmpty)
        let r = try await handlers["answer-question"]!(["session_id": .string(session.id.uuidString), "answers": one])
        #expect(r["delivered"] == .string("picker"))
        #expect(picker.answers == ["Which pet?": "Dog"])
    }

    @Test("Without tool_id, no open question or several is an error naming them")
    func answerNeedsOneOpenQuestion() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let picker = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        let one: JSONValue = .array([.object(["selected": .array([.int(0)])])])
        let (s1, h1) = try questionFixture(f, transcript: "", picker: picker)
        do {
            _ = try await h1["answer-question"]!(["session_id": .string(s1.id.uuidString), "answers": one])
            Issue.record("expected an error")
        } catch {
            #expect(error.localizedDescription.contains("no open question"))
        }
        let two = Self.petCall + Self.petCall.replacingOccurrences(of: "toolu_pet", with: "toolu_pet2")
        let (s2, h2) = try questionFixture(f, transcript: two, picker: picker)
        do {
            _ = try await h2["answer-question"]!(["session_id": .string(s2.id.uuidString), "answers": one])
            Issue.record("expected an error")
        } catch {
            #expect(error.localizedDescription.contains("toolu_pet, toolu_pet2"))
        }
        #expect(picker.keys.isEmpty)
    }

    @Test("An SDK session's question is answered as data through the runtime, with no keys")
    func answerAnSDKQuestion() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        var session = Session(name: "sdk-ask", kind: .work, agentKind: .claudeCode)
        session.agentRuntime = .sdk
        f.appState.sessions.append(session)
        let runtime = FakeAgentRuntime()
        let requests = FakeRequestSource()
        let question = RuntimeFixtures.question()
        requests.set(session.id, [question])
        runtime.attach(session.id, turn: "running", pending: [question.requestID])
        let picker = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        let handlers = makeEngineChatHandlers(
            appState: f.appState, questionIO: picker.io,
            inputRouter: AgentInputRouter(appState: f.appState, runtime: runtime, requests: requests))
        let r = try await handlers["answer-question"]!([
            "session_id": .string(session.id.uuidString), "tool_id": .string("toolu_pet"),
            "answers": .array([
                .object(["selected": .array([.int(0)])]),
                .object(["selected": .array([.int(1)])]),
            ]),
        ])
        #expect(r == ["delivered": .string("runtime"), "request_id": .string(question.requestID)])
        #expect(runtime.responded.first?.response.answers == ["q1": ["Cat"], "q2": ["M"]])
        #expect(picker.keys.isEmpty)
    }

    // MARK: answer-question over MCP (CROW-1562)

    private static let grant = UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!
    private static let mcpCaller = MCPCaller(
        kind: .oauth, credentialID: grant, tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd1234")

    private func mcpAnswer(
        _ handlers: [String: CommandRouter.Handler], _ session: Session, _ answers: JSONValue
    ) async throws -> [String: JSONValue] {
        try await handlers["answer-question"]!([
            "session_id": .string(session.id.uuidString), "tool_id": .string("toolu_pet"), "answers": answers,
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: Self.mcpCaller, tool: "answer_question").json,
        ])
    }

    /// The agent owns its pane: tmux reports `claude` for every terminal.
    private func agentPane(_ f: Fixture) -> @MainActor @Sendable () -> [UUID: String]? {
        let appState = f.appState
        return {
            Dictionary(uniqueKeysWithValues: appState.terminals.values.flatMap { $0 }.map { ($0.id, "claude") })
        }
    }

    @Test("Over MCP, free text typed into the picker carries the remote marker")
    func mcpAnswerMarksOther() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let picker = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        let (session, handlers) = try questionFixture(
            f, transcript: Self.petCall, picker: picker, paneCommands: agentPane(f))
        let r = try await mcpAnswer(handlers, session, .array([.object(["other": .string("Hamster")])]))
        #expect(r["delivered"] == .string("picker"))
        #expect(picker.answers == ["Which pet?": "[via MCP: Claude 1a2b3c4d] Hamster"])
        // Option indices carry no text and stay unmarked.
        let picker2 = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        let (s2, h2) = try questionFixture(f, transcript: Self.petCall, picker: picker2, paneCommands: agentPane(f))
        _ = try await mcpAnswer(h2, s2, .array([.object(["selected": .array([.int(1)])])]))
        #expect(picker2.answers == ["Which pet?": "Dog"])
    }

    @Test("Over MCP, the fallback message is marked as a whole, not only its free text")
    func mcpAnswerMarksFallback() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let picker = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        picker.dropKey = "2" // the Dog pick never shows, so the driver falls back
        let (session, handlers) = try questionFixture(
            f, transcript: Self.petCall, picker: picker, paneCommands: agentPane(f))
        let r = try await mcpAnswer(handlers, session, .array([.object(["selected": .array([.int(1)])])]))
        #expect(r["delivered"] == .string("fallback"))
        #expect(picker.pasted == ["[via MCP: Claude 1a2b3c4d] Pet: Dog\n"])
    }

    @Test("Over MCP, a blocked session, a shell pane and the rate limit refuse before any key")
    func mcpAnswerGuards() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let one: JSONValue = .array([.object(["selected": .array([.int(0)])])])

        let p1 = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        let (s1, h1) = try questionFixture(f, transcript: Self.petCall, picker: p1, paneCommands: agentPane(f))
        let idx = try #require(f.appState.sessions.firstIndex { $0.id == s1.id })
        f.appState.sessions[idx].mcpWritesBlocked = true
        await #expect(throws: (any Error).self) { _ = try await self.mcpAnswer(h1, s1, one) }
        #expect(p1.keys.isEmpty)
        // The Chat card (no mcp_origin) is not affected by the MCP opt-out.
        _ = try await answer(h1, s1, one)
        #expect(p1.answers == ["Which pet?": "Cat"])

        let p2 = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        let (s2, h2) = try questionFixture(
            f, transcript: Self.petCall, picker: p2, paneCommands: { nil })
        await #expect(throws: (any Error).self) { _ = try await self.mcpAnswer(h2, s2, one) }
        #expect(p2.keys.isEmpty)

        let limiter = MCPRateLimiter(policy: { _ in
            MCPRateLimiter.Policy(
                perCredential: nil,
                perTargetSession: MCPRateLimiter.Limit(count: 1, window: 60, label: "1 per minute per session"))
        })
        let p3 = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        let (s3, h3) = try questionFixture(
            f, transcript: Self.petCall, picker: p3, paneCommands: agentPane(f), limiter: limiter)
        _ = try await mcpAnswer(h3, s3, one)
        do {
            _ = try await mcpAnswer(h3, s3, one)
            Issue.record("expected the rate limit")
        } catch {
            #expect(error.localizedDescription.contains("1 per minute per session"))
        }
    }

    /// What tmux reports for every pane, changeable mid-call.
    @MainActor
    private final class PaneCommand {
        var command = "claude"
        var reads = 0
    }

    @Test("Over MCP, a pane that turns into a shell during the picker stops the fallback paste")
    func mcpFallbackRechecksPane() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let picker = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        picker.dropKey = "2" // the driver falls back
        let pane = PaneCommand()
        let appState = f.appState
        let (session, handlers) = try questionFixture(
            f, transcript: Self.petCall, picker: picker,
            paneCommands: {
                pane.reads += 1
                // The up-front check sees the agent; by the fallback it has exited.
                let command = pane.reads > 1 ? "zsh" : pane.command
                return Dictionary(uniqueKeysWithValues: appState.terminals.values.flatMap { $0 }.map { ($0.id, command) })
            })
        do {
            _ = try await mcpAnswer(handlers, session, .array([.object(["selected": .array([.int(1)])])]))
            Issue.record("expected the fallback to refuse")
        } catch {
            #expect(error.localizedDescription.contains("at a shell"), "\(error.localizedDescription)")
        }
        #expect(pane.reads >= 2, "read again at the fallback, not only up front")
        #expect(picker.pasted.isEmpty, "nothing pasted into a shell")
    }

    @Test("Over MCP, blocking the session while the picker runs stops the fallback paste")
    func mcpFallbackRechecksOptOut() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let picker = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        picker.dropKey = "2"
        let pane = PaneCommand()
        let appState = f.appState
        let (session, handlers) = try questionFixture(
            f, transcript: Self.petCall, picker: picker,
            paneCommands: {
                pane.reads += 1
                // The operator presses Block MCP prompts after the up-front check.
                if pane.reads > 1, let i = appState.sessions.firstIndex(where: { $0.name == "ask" }) {
                    appState.sessions[i].mcpWritesBlocked = true
                }
                return Dictionary(uniqueKeysWithValues: appState.terminals.values.flatMap { $0 }.map { ($0.id, "claude") })
            })
        do {
            _ = try await mcpAnswer(handlers, session, .array([.object(["selected": .array([.int(1)])])]))
            Issue.record("expected the fallback to refuse")
        } catch {
            #expect(error.localizedDescription.contains("blocked MCP writes"), "\(error.localizedDescription)")
        }
        #expect(picker.pasted.isEmpty)
    }

    // MARK: pasted content (CROW-1551)

    @Test("get-session-transcript carries a paste's body and the raw source only when there is one")
    func transcriptEncodesPastes() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let raw = "look\n\n<pasted_content id=\"ab\">\n# log\n</pasted_content id=\"ab\">\n"
        let lines = [raw, "plain"].map { content -> String in
            let obj: [String: Any] = ["type": "user", "isSidechain": false,
                                      "message": ["role": "user", "content": content]]
            return String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
        }.joined(separator: "\n") + "\n"
        let picker = AskUserQuestionDriverTests.FakePicker([])
        let (session, handlers) = try questionFixture(f, transcript: lines, picker: picker)
        let r = try await handlers["get-session-transcript"]!(["session_id": .string(session.id.uuidString)])
        guard case .array(let events)? = r["events"], events.count == 2,
              case .object(let withPaste) = events[0], case .object(let plain) = events[1] else {
            Issue.record("expected two events, got \(String(describing: r["events"]))")
            return
        }
        #expect(withPaste["text"] == .string("look"))
        #expect(withPaste["pastes"] == .array([.object(["text": .string("# log"), "offset": .int(4)])]))
        #expect(withPaste["source"] == .string(raw.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(plain["text"] == .string("plain"))
        #expect(plain["pastes"] == nil && plain["source"] == nil)
    }

    // MARK: compaction summary (CROW-1576)

    @Test("get-session-transcript carries a compaction summary on its notice, and nothing extra elsewhere")
    func transcriptEncodesCompactSummary() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let summary = "This session is being continued.\n\n<system-reminder>x</system-reminder>\n## Next\nRun it."
        let records: [[String: Any]] = [
            ["type": "system", "subtype": "compact_boundary", "uuid": "bnd-1", "isSidechain": false],
            ["type": "user", "isSidechain": false, "isCompactSummary": true, "parentUuid": "bnd-1",
             "message": ["role": "user", "content": summary]],
            ["type": "user", "isSidechain": false, "message": ["role": "user", "content": "plain"]],
        ]
        let lines = records.map {
            String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self)
        }.joined(separator: "\n") + "\n"
        let picker = AskUserQuestionDriverTests.FakePicker([])
        let (session, handlers) = try questionFixture(f, transcript: lines, picker: picker)
        let r = try await handlers["get-session-transcript"]!(["session_id": .string(session.id.uuidString)])
        guard case .array(let events)? = r["events"], events.count == 2,
              case .object(let notice) = events[0], case .object(let plain) = events[1] else {
            Issue.record("expected two events, got \(String(describing: r["events"]))")
            return
        }
        #expect(notice["kind"] == .string("notice"))
        #expect(notice["text"] == .string("Conversation compacted"))
        #expect(notice["compact_summary"] == .string(summary))
        #expect(notice["compact_id"] == .string("bnd-1"))
        #expect(plain["kind"] == .string("user"))
        #expect(plain["compact_summary"] == nil && plain["compact_id"] == nil)
    }

    // MARK: agent_state for MCP (CROW-1559)

    @Test("get-session-transcript adds agent_state only when asked, and only then reads tmux")
    func transcriptAgentStateIsOptIn() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let reads = PaneReadCounter()
        let picker = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        let (session, handlers) = try questionFixture(
            f, transcript: Self.petCall, picker: picker, paneCommands: { reads.bump(); return nil })
        let transcript = try #require(handlers["get-session-transcript"])

        let plain = try await transcript(["session_id": .string(session.id.uuidString)])
        #expect(plain["agent_state"] == nil)
        #expect(reads.count == 0, "the Chat view's poll must not pay for a tmux read")

        let asked = try await transcript([
            "session_id": .string(session.id.uuidString), "include_agent_state": .bool(true),
        ])
        let state = try #require(asked["agent_state"])
        #expect(state.stringValue.map { AgentReadinessState(rawValue: $0) != nil } ?? (state == .null))
        #expect(reads.count == 1)
        #expect(asked["supported"] == .bool(true))
        #expect(asked["doing_now"] == nil, "terminal sessions get no runtime fields")
    }

    @Test("for an SDK session, include_agent_state adds the runtime's doing_now, pending_request and subagents")
    func transcriptAgentStateForAnSDKSession() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let reads = PaneReadCounter()
        let picker = AskUserQuestionDriverTests.FakePicker([AskUserQuestionDriverTests.pet])
        let (session, handlers) = try questionFixture(
            f, transcript: Self.petCall, picker: picker, paneCommands: { reads.bump(); return nil })
        let index = try #require(f.appState.sessions.firstIndex { $0.id == session.id })
        f.appState.sessions[index].agentRuntime = .sdk
        let question = AgentRuntimeRequest(
            requestID: "req:pet", itemID: "item:pet", turnID: "turn:1", kind: .userInput, status: .pending,
            responseCapability: .live(supportsFeedback: nil), createdAt: "2026-12-08T20:00:04.000Z",
            toolName: "AskUserQuestion",
            questions: [AgentRuntimeQuestion(
                id: "q1", header: "Pet", question: "Which pet?", multiSelect: false,
                options: [.init(label: "Cat", description: "meow"), .init(label: "Dog")])])
        f.appState.hookState(for: session.id).runtimeStatus = RuntimeSessionStatus.derive(
            .init(runner: .live,
                  status: AgentSessionStatus(sessionID: session.id, runStatus: .waiting, activeTurnID: "turn:1",
                                             runningSubagents: 2),
                  pendingRequests: [question]),
            now: Date())

        let transcript = try #require(handlers["get-session-transcript"])
        let asked = try await transcript([
            "session_id": .string(session.id.uuidString), "include_agent_state": .bool(true),
        ])
        #expect(reads.count == 0, "an SDK session reads no pane")
        #expect(asked["agent_state"] == .string("waiting_permission"))
        #expect(asked["doing_now"] == .string("Waiting for your answer"))
        #expect(asked["running_subagents"] == .int(2))
        let pending = try #require(asked["pending_request"]?.objectValue)
        #expect(pending["id"] == .string("req:pet"))
        #expect(pending["kind"] == .string("user_input"))
        #expect(pending["item_id"] == .string("item:pet"))
        let questions = try #require(pending["questions"]?.arrayValue)
        #expect(questions.count == 1)
        #expect(questions.first?.objectValue?["question"] == .string("Which pet?"))
        #expect(questions.first?.objectValue?["options"]?.arrayValue?.count == 2)
        // The transcript is still read.
        #expect(asked["supported"] == .bool(true))
    }
}

private final class PaneReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.withLock { n += 1 } }
    var count: Int { lock.withLock { n } }
}
