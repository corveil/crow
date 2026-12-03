import Foundation
import Testing
import CrowCore
import CrowIPC
import CrowPersistence
@testable import CrowEngine

/// crowd's half of MCP `explore_todo` / `ticket_todo` (#1496, ADR 0019
/// CROW-1561 decision 4(b)): `todo-explore` / `todo-ticket` with an
/// `mcp_origin`, through `EngineMCPGuard.dispatchTodo`. Synthetic items in a
/// temporary store; spawning, tmux and the pane's foreground command are
/// stubbed, so no Manager starts.
@Suite("MCP explore_todo and ticket_todo in crowd (#1496)")
@MainActor
struct MCPTodoDispatchTests {

    static let grant = UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!
    static let oauth = MCPCaller(kind: .oauth, credentialID: grant, tokenID: UUID(),
                                 label: "Claude", tokenPrefix: "AbCd1234")
    static let marker = "[via MCP: Claude 1a2b3c4d] "

    nonisolated static let corveil = WorkspaceInfo(name: "Corveil", alwaysInclude: ["corveil/*"])
    nonisolated static let acme = WorkspaceInfo(name: "Acme")
    nonisolated static var config: AppConfig {
        var config = AppConfig()
        config.workspaces = [corveil, acme]
        return config
    }

    /// What the stubs saw.
    @MainActor final class World {
        var created: [(name: String, brief: String, workspaceID: UUID?)] = []
        var createdIDs: [UUID] = []
        var typed: [(UUID, String)] = []
        var sentLocally: [(UUID, String)] = []
        var paneCommand: String? = "claude"
        /// Pane commands for successive reads, before `paneCommand` applies:
        /// lets the agent leave its pane between the two live-path checks.
        var paneSequence: [String?] = []
        var tmuxFails = false
        var files: [String] = []
    }

    struct TmuxRefused: Error, CustomStringConvertible {
        var description: String { "can't find pane" }
    }

    struct Fixture {
        let repo: TodoRepository
        let appState: AppState
        let world: World
        let root: URL
        let manager: Session
        let terminal: SessionTerminal

        @MainActor func cleanUp() {
            try? FileManager.default.removeItem(at: root)
            for path in world.files { try? FileManager.default.removeItem(atPath: path) }
        }
    }

    private func fixture() throws -> Fixture {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1496-dispatch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = TodoRepository(store: JSONStore(directory: root.appendingPathComponent("store")))
        let appState = AppState()
        // An extra Manager, available for items linked to a live Manager.
        let manager = Session(name: "Manager 2", kind: .manager, agentKind: .claudeCode, workspaceID: Self.corveil.id)
        let terminal = SessionTerminal(sessionID: manager.id, name: "Manager 2", cwd: root.path, isManaged: true)
        appState.sessions = [manager]
        appState.terminals[manager.id] = [terminal]
        return Fixture(repo: repo, appState: appState, world: World(), root: root,
                       manager: manager, terminal: terminal)
    }

    private func item(
        _ f: Fixture, note: String = "", linkedTo session: UUID? = nil, ticketURL: String? = nil
    ) -> TodoItem {
        var item = TodoItem(text: "iOS keyboard covers the cursor", note: note, workspace: "Corveil")
        if let session { item.links.append(TodoLink(type: .session, sessionID: session, label: "Manager 2")) }
        if let ticketURL { item.links.append(TodoLink(type: .ticket, url: ticketURL, label: "ticket")) }
        f.repo.save(item)
        return item
    }

    private func effects(_ f: Fixture) -> ScratchManagerOpen.Effects {
        let world = f.world
        let appState = f.appState
        return ScratchManagerOpen.Effects(
            createManager: { name, _, brief, workspaceID in
                // As `createManagerSession` does: the brief file, then a pane.
                let id = UUID()
                let path = TodoRPC.explorePromptPath(sessionID: id)
                TodoRPC.writeBriefFile(brief, to: path)
                world.files.append(path)
                world.created.append((name, brief, workspaceID))
                world.createdIDs.append(id)
                appState.terminals[id] = [SessionTerminal(sessionID: id, name: name, cwd: "/tmp", isManaged: true)]
                return id
            },
            managerTerminal: { id in await MainActor.run { appState.terminals[id]?.first } },
            sendLine: { id, line in
                await MainActor.run { world.sentLocally.append((id, line)) }
                return true
            })
    }

    private func mcp(_ f: Fixture, caller: MCPCaller = oauth) -> ScratchManagerOpen.MCP {
        let world = f.world
        let terminal = f.terminal
        return ScratchManagerOpen.MCP(
            caller: caller,
            paneCommands: {
                let command = world.paneSequence.isEmpty ? world.paneCommand : world.paneSequence.removeFirst()
                return command.map { [terminal.id: $0] } ?? [:]
            },
            deliverText: { terminal, text in
                if world.tmuxFails { throw TmuxRefused() }
                world.typed.append((terminal.id, text))
            })
    }

    private func dispatch(
        _ f: Fixture, _ mode: ScratchManagerOpen.Mode, _ item: TodoItem,
        extra: [String: JSONValue] = [:], limiter: MCPRateLimiter = MCPRateLimiter(),
        caller: MCPCaller = oauth, tmux: Bool = true
    ) async throws -> [String: JSONValue] {
        let origin = MCPWriteOrigin(caller: caller, tool: mode.mcpTool)
        var params: [String: JSONValue] = ["todo_id": .string(item.id.uuidString), MCPWriteOrigin.paramKey: origin.json]
        params.merge(extra) { $1 }
        // Track the live Manager's brief file so it is cleaned up.
        f.world.files.append(TodoRPC.explorePromptPath(sessionID: f.manager.id))
        return try await EngineMCPGuard.dispatchTodo(
            origin: origin, mode: mode, params: params, repo: f.repo, appState: f.appState,
            devRoot: f.root.path, config: { Self.config }, limiter: limiter,
            effects: tmux ? effects(f) : nil, mcp: mcp(f, caller: caller))
    }

    // MARK: - New Manager

    @Test("explore_todo opens a Manager on the item's workspace with the item's text and note marked in its brief")
    func exploreNewManager() async throws {
        let f = try fixture()
        defer { f.cleanUp() }
        var item = item(f, note: "Seen on iPhone 15")
        item.tags = ["ios", "keyboard"]
        f.repo.save(item)
        // The RPC's one-launch overrides are ignored in MCP mode.
        let result = try await dispatch(
            f, .explore, item, extra: ["workspace": .string("Acme"), "agent_kind": .string("codex")])

        let created = try #require(f.world.created.first)
        #expect(f.world.created.count == 1)
        #expect(created.workspaceID == Self.corveil.id, "the item's workspace, not the caller's override")
        #expect(created.name == "iOS keyboard covers the cursor", "the sidebar name is the unmarked text")
        #expect(created.brief.contains("## Scratch item\n\(Self.marker)iOS keyboard covers the cursor\n"))
        #expect(created.brief.contains("## Notes\n\(Self.marker)Seen on iPhone 15\n"))
        #expect(created.brief.contains("Tags: \(Self.marker)ios, keyboard\n"), "tags are caller text too")
        #expect(created.brief.hasPrefix("You are exploring"), "Crow's own instructions come first")
        #expect(f.world.typed.isEmpty && f.world.sentLocally.isEmpty, "a new Manager takes its brief as argv")

        let id = try #require(f.world.createdIDs.first)
        #expect(result["session_id"] == .string(id.uuidString))
        #expect(result["seeded"] == .bool(true))
        #expect(result["marked_as"] == .string("[via MCP: Claude 1a2b3c4d]"))
        #expect(result["workspace_name"] == .string("Corveil"))

        let stored = try #require(f.repo.find(id: item.id))
        #expect(stored.text == "iOS keyboard covers the cursor", "the stored item is not marked")
        #expect(stored.note == "Seen on iPhone 15")
        #expect(stored.tags == ["ios", "keyboard"])
        #expect(stored.state == .exploring)
        #expect(stored.linkedSessionID == id)
    }

    @Test("ticket_todo opens a /crow-diagnose Manager, stamps the item, and a repeat within the window opens nothing")
    func ticketNewManager() async throws {
        let f = try fixture()
        defer { f.cleanUp() }
        let item = item(f)
        let limiter = MCPRateLimiter()
        let first = try await dispatch(f, .ticket, item, limiter: limiter)
        let brief = try #require(f.world.created.first?.brief)
        #expect(brief.contains("/crow-diagnose \(item.id.uuidString) --yes"))
        #expect(brief.contains("## Scratch item\n\(Self.marker)iOS keyboard covers the cursor\n"))
        #expect(first["marked_as"] == .string("[via MCP: Claude 1a2b3c4d]"))
        #expect(f.repo.find(id: item.id)?.ticketRequestedAt != nil)

        // The item now links that Manager, but the dispatch window short-circuits first.
        let again = try await dispatch(f, .ticket, item, limiter: limiter)
        #expect(again["already_dispatched"] == .bool(true))
        #expect(f.world.created.count == 1)
    }

    @Test("ticket_todo refuses an item that already has a ticket")
    func ticketAlreadyTicketed() async throws {
        let f = try fixture()
        defer { f.cleanUp() }
        let item = item(f, ticketURL: "https://github.com/corveil/crow/issues/1")
        await #expect(throws: (any Error).self) { _ = try await dispatch(f, .ticket, item) }
        #expect(f.world.created.isEmpty)
    }

    @Test("Without tmux the call is refused and nothing spawns")
    func noTmux() async throws {
        let f = try fixture()
        defer { f.cleanUp() }
        let item = item(f)
        do {
            _ = try await dispatch(f, .explore, item, tmux: false)
            Issue.record("expected a refusal")
        } catch {
            #expect(error.localizedDescription.contains("requires tmux"))
        }
    }

    // MARK: - Live Manager

    @Test("On a live Manager, the brief file is rewritten with the text marked and only the pointer is typed into its agent pane")
    func liveManagerTypesPointer() async throws {
        let f = try fixture()
        defer { f.cleanUp() }
        let item = item(f, linkedTo: f.manager.id)
        let result = try await dispatch(f, .explore, item)

        let path = TodoRPC.explorePromptPath(sessionID: f.manager.id)
        #expect(f.world.created.isEmpty, "no new Manager")
        #expect(f.world.sentLocally.isEmpty, "MCP mode types through its own guarded delivery")
        #expect(f.world.typed.count == 1)
        #expect(f.world.typed.first?.0 == f.terminal.id)
        #expect(f.world.typed.first?.1 == "Read and follow the instructions in \(path)\n")
        let brief = try String(contentsOfFile: path, encoding: .utf8)
        #expect(brief.contains("## Scratch item\n\(Self.marker)iOS keyboard covers the cursor\n"))
        #expect(result["session_id"] == .string(f.manager.id.uuidString))
        #expect(result["seeded"] == .bool(true))
        #expect(result["marked_as"] == .string("[via MCP: Claude 1a2b3c4d]"))
        #expect(result["warning"] == nil)
        #expect(f.repo.find(id: item.id)?.state == .exploring)
    }

    @Test("ticket_todo on a live Manager types the pointer, then stamps the item")
    func liveManagerTicket() async throws {
        let f = try fixture()
        defer { f.cleanUp() }
        let item = item(f, linkedTo: f.manager.id)
        _ = try await dispatch(f, .ticket, item)
        #expect(f.world.typed.count == 1)
        let brief = try String(contentsOfFile: TodoRPC.explorePromptPath(sessionID: f.manager.id), encoding: .utf8)
        #expect(brief.contains("/crow-diagnose \(item.id.uuidString) --yes"))
        #expect(f.repo.find(id: item.id)?.ticketRequestedAt != nil)
    }

    @Test("On a live Manager: refused when blocked, at a shell, unknown, waiting on a prompt, or when tmux drops the line")
    func liveManagerRefusals() async throws {
        enum Setup { case blocked, shell, unknown, waiting, tmuxFails }
        let cases: [(Setup, String)] = [
            (.blocked, "blocked MCP writes"),
            (.shell, "at a shell"),
            (.unknown, "can't confirm"),
            (.waiting, "waiting on a permission prompt"),
            (.tmuxFails, "did not reach the Manager"),
        ]
        for mode in [ScratchManagerOpen.Mode.explore, .ticket] {
            for (setup, needle) in cases {
                let f = try fixture()
                defer { f.cleanUp() }
                switch setup {
                case .blocked: f.appState.sessions[0].mcpWritesBlocked = true
                case .shell: f.world.paneCommand = "zsh"
                case .unknown: f.world.paneCommand = nil
                case .waiting:
                    let hook = f.appState.hookState(for: f.manager.id)
                    hook.activityState = .waiting
                    hook.pendingNotification = HookNotification(message: "Allow?", notificationType: "permission_prompt")
                case .tmuxFails: f.world.tmuxFails = true
                }
                let item = item(f, linkedTo: f.manager.id)
                do {
                    _ = try await dispatch(f, mode, item)
                    Issue.record("\(mode) \(setup): expected a refusal containing \"\(needle)\"")
                } catch {
                    #expect(error.localizedDescription.contains(needle), "\(mode) \(setup): \(error.localizedDescription)")
                }
                #expect(f.world.typed.isEmpty && f.world.sentLocally.isEmpty && f.world.created.isEmpty)
                let stored = try #require(f.repo.find(id: item.id))
                #expect(stored.ticketRequestedAt == nil, "\(mode) \(setup): a refusal leaves the dispatch window open")
                #expect(stored.state == .captured)
                #expect(!FileManager.default.fileExists(atPath: TodoRPC.explorePromptPath(sessionID: f.manager.id)),
                        "\(mode) \(setup): a refusal writes no brief")
            }
        }
    }

    @Test("A refusal after the brief is written puts the Manager's previous brief back")
    func liveRefusalRestoresPreviousBrief() async throws {
        enum Late { case tmuxFails, agentLeftPane }
        for mode in [ScratchManagerOpen.Mode.explore, .ticket] {
            for late in [Late.tmuxFails, .agentLeftPane] {
                let f = try fixture()
                defer { f.cleanUp() }
                let path = TodoRPC.explorePromptPath(sessionID: f.manager.id)
                let earlier = "The brief an earlier pointer told this Manager to read.\n"
                try earlier.write(toFile: path, atomically: true, encoding: .utf8)
                switch late {
                case .tmuxFails: f.world.tmuxFails = true
                // The first check sees the agent; the check next to the paste sees a shell.
                case .agentLeftPane: f.world.paneSequence = ["claude", "zsh"]
                }
                let item = item(f, linkedTo: f.manager.id)
                await #expect(throws: (any Error).self) { _ = try await dispatch(f, mode, item) }
                #expect(try String(contentsOfFile: path, encoding: .utf8) == earlier, "\(mode) \(late)")
                #expect(f.world.typed.isEmpty)
                #expect(f.repo.find(id: item.id)?.ticketRequestedAt == nil)
            }
        }
    }

    @Test("An item linked to the primary Manager is refused: Crow never types MCP text into the primary")
    func primaryRefused() async throws {
        let f = try fixture()
        defer { f.cleanUp() }
        let primary = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager)
        let primaryTerminal = SessionTerminal(sessionID: primary.id, name: "Manager", cwd: "/tmp", isManaged: true)
        f.appState.sessions.append(primary)
        f.appState.terminals[primary.id] = [primaryTerminal]
        let item = item(f, linkedTo: primary.id)
        do {
            _ = try await dispatch(f, .explore, item)
            Issue.record("expected a refusal")
        } catch {
            #expect(error.localizedDescription.contains("primary Manager"))
        }
        #expect(f.world.typed.isEmpty && f.world.created.isEmpty)
    }

    // MARK: - Rate limit

    @Test("Dispatch shares the sessions:spawn budget, refused calls count, and another grant has its own")
    func rateLimitShared() async throws {
        let f = try fixture()
        defer { f.cleanUp() }
        let limiter = MCPRateLimiter()
        // One start_work-style spawn already spent from this grant's budget.
        #expect(limiter.admit(caller: Self.oauth, scope: .sessionsSpawn, sessionID: nil) == nil)
        // A refused call (unknown item) still counts.
        let missing = TodoItem(text: "never saved")
        await #expect(throws: (any Error).self) { _ = try await dispatch(f, .explore, missing, limiter: limiter) }
        _ = try await dispatch(f, .explore, item(f), limiter: limiter)
        do {
            _ = try await dispatch(f, .ticket, item(f), limiter: limiter)
            Issue.record("the fourth spawn in an hour must be refused")
        } catch {
            #expect(error.localizedDescription.contains("3 per hour per grant"))
        }
        #expect(f.world.created.count == 1)

        let other = MCPCaller(kind: .oauth, credentialID: UUID(), tokenID: UUID(), label: "Other", tokenPrefix: "ZzZz9999")
        _ = try await dispatch(f, .explore, item(f), limiter: limiter, caller: other)
        #expect(f.world.created.count == 2)
    }

    // MARK: - Local calls are unchanged

    @Test("A local todo-explore on a live Manager still uses sendToManager, unmarked, with overrides honored")
    func localPathUnchanged() async throws {
        let f = try fixture()
        defer { f.cleanUp() }
        f.world.files.append(TodoRPC.explorePromptPath(sessionID: f.manager.id))
        let live = item(f, linkedTo: f.manager.id)
        let result = try await ScratchManagerOpen.open(
            mode: .explore, params: ["todo_id": .string(live.id.uuidString)], repo: f.repo,
            appState: f.appState, devRoot: f.root.path, config: { Self.config }, effects: effects(f))
        #expect(f.world.sentLocally.count == 1)
        #expect(f.world.typed.isEmpty)
        #expect(result["marked_as"] == nil)
        let brief = try String(contentsOfFile: TodoRPC.explorePromptPath(sessionID: f.manager.id), encoding: .utf8)
        #expect(!brief.contains("[via MCP"))

        let fresh = item(f)
        _ = try await ScratchManagerOpen.open(
            mode: .explore, params: ["todo_id": .string(fresh.id.uuidString), "workspace": .string("Acme")],
            repo: f.repo, appState: f.appState, devRoot: f.root.path, config: { Self.config }, effects: effects(f))
        #expect(f.world.created.first?.workspaceID == Self.acme.id)
        #expect(f.world.created.first?.brief.contains("[via MCP") == false)
    }
}
