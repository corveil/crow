import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

/// Explore and Ticket on a Scratch item: `todo-explore` and `todo-ticket`
/// (CROW-1289, CROW-1416). Both open a Manager with a brief built from the
/// item, or point the item's live Manager at a rewritten brief. The brief is
/// the only difference: Explore is read-only; Ticket runs `/crow-diagnose` on
/// the item and attaches what it files with `todo link`.
///
/// Moved here from CrowDaemon's `TodoRPCHandlers` for MCP's `explore_todo` and
/// `ticket_todo` (#1496), so both paths, and the guards MCP mode adds to them,
/// are testable without a daemon. Everything that touches tmux or spawns an
/// agent comes in as ``Effects``.
public enum ScratchManagerOpen {

    public enum Mode: String, Sendable {
        case explore
        case ticket

        /// The MCP tool that dispatches it.
        public var mcpTool: String { self == .explore ? "explore_todo" : "ticket_todo" }
    }

    /// Spawning and typing, injected. Production passes the daemon's
    /// `SessionService` and tmux paths; tests pass stubs, so nothing spawns.
    public struct Effects: Sendable {
        /// Create a Manager that takes `brief` as argv on first launch, on the
        /// Manager default runtime
        /// (`SessionService.createManagerSessionOnTheDefaultRuntime`, which
        /// waits for crowd's first host check where that decides it,
        /// crow#1875). Returns its id.
        public var createManager: @MainActor @Sendable (
            _ name: String, _ agentKind: AgentKind?, _ brief: String, _ workspaceID: UUID?
        ) async -> UUID
        /// The Manager's first terminal, waiting briefly for it; nil if it
        /// never appears.
        public var managerTerminal: @Sendable (UUID) async -> SessionTerminal?
        /// Type one line into a live Manager, waiting for its agent
        /// (the daemon's `sendToManager`). Local calls only: MCP mode types
        /// through ``MCP/deliverText`` after its own checks.
        public var sendLine: @Sendable (UUID, String) async -> Bool
        /// For a Manager on the SDK runtime (crow#1634): whether its runner
        /// acknowledged the brief, its first message (receipt
        /// `seed:<session>`), once its launch is done. Nil for a Manager in a
        /// terminal, whose brief rides its launch as argv.
        public var runtimeSeeded: @Sendable (UUID) async -> Bool?

        public init(
            createManager: @escaping @MainActor @Sendable (String, AgentKind?, String, UUID?) async -> UUID,
            managerTerminal: @escaping @Sendable (UUID) async -> SessionTerminal?,
            sendLine: @escaping @Sendable (UUID, String) async -> Bool,
            runtimeSeeded: @escaping @Sendable (UUID) async -> Bool? = { _ in nil }
        ) {
            self.createManager = createManager
            self.managerTerminal = managerTerminal
            self.sendLine = sendLine
            self.runtimeSeeded = runtimeSeeded
        }
    }

    /// MCP mode (#1496, ADR 0019 CROW-1561 decision 4(b)): what changes when
    /// `explore_todo` or `ticket_todo` makes the call.
    ///
    /// - The item's text, note and tags are caller-supplied prompt text, so the
    ///   brief carries them behind the `[via MCP: …] ` marker (3b).
    /// - The `workspace` and `agent_kind` overrides are ignored: the item's own
    ///   values decide, as they do for a Manager opened from the board.
    /// - On the live-Manager path the pointer line is typed only into an extra
    ///   Manager whose operator hasn't blocked MCP writes (3d), whose agent
    ///   owns the pane and isn't waiting on a prompt (decision 2), and never
    ///   into the primary (3e). It is typed through `deliverText`, which throws
    ///   when tmux doesn't take it, and a refusal is an error, not a warning.
    public struct MCP: Sendable {
        public var caller: MCPCaller
        public var paneCommands: @MainActor @Sendable () -> [UUID: String]?
        public var deliverText: @MainActor @Sendable (SessionTerminal, String) throws -> Void
        /// The input route to a live Manager on the SDK runtime (crow#1634).
        /// Nil where crowd runs no SDK runtime: such a Manager is refused.
        public var router: AgentInputRouter?

        public init(
            caller: MCPCaller,
            paneCommands: @escaping @MainActor @Sendable () -> [UUID: String]? = { TerminalRouter.paneCurrentCommands() },
            deliverText: @escaping @MainActor @Sendable (SessionTerminal, String) throws -> Void = {
                try TerminalRouter.deliver($0, text: $1)
            },
            router: AgentInputRouter? = nil
        ) {
            self.caller = caller
            self.paneCommands = paneCommands
            self.deliverText = deliverText
            self.router = router
        }
    }

    /// Open (or re-point) the item's Manager.
    ///
    /// - Parameter effects: nil when the daemon has no tmux. A repeat Ticket
    ///   inside the dispatch window still answers `already_dispatched`.
    public static func open(
        mode: Mode,
        params: [String: JSONValue],
        repo: TodoRepository,
        appState: AppState,
        devRoot: String,
        config loadConfig: @Sendable () -> AppConfig,
        effects: Effects?,
        mcp: MCP? = nil
    ) async throws -> [String: JSONValue] {
        let rejectIfTicketed = mode == .ticket
        // MCP mode reads only the item id: the item's own workspace and agent
        // decide the launch.
        let params = mcp == nil ? params : params.filter { $0.key == "todo_id" }
        var item = try requireItem(params, repo: repo)
        if rejectIfTicketed, let existing = item.linkedTicketURL {
            throw RPCError.applicationError(
                "This item already has a ticket (\(existing)). Use `crow todo work` to start a session.")
        }
        // Before the URL exists, a second Ticket within the dispatch TTL must
        // not open another Manager. Checked before the tmux requirement so a
        // repeat click is a no-op even when this process cannot launch one.
        if rejectIfTicketed, TodoRPC.isTicketDispatchPending(item) {
            return [
                "todo": TodoRPC.todoJSON(item),
                "ok": .bool(true),
                "already_dispatched": .bool(true),
            ]
        }
        guard let effects else {
            throw RPCError.applicationError(
                "Opening a Manager for a Scratch item requires tmux on the daemon host")
        }
        var liveManager: Session?
        if let existing = item.linkedSessionID {
            liveManager = await MainActor.run {
                appState.sessions.first { $0.id == existing && $0.kind == .manager }
            }
        }
        // crow#1805: an item linked to the primary Manager types nothing into
        // it while deterministic dispatch locks it. Checked before anything is
        // written or stamped.
        if let manager = liveManager, PrimaryManagerLock.isPrimary(manager.id), PrimaryManagerLock.isOn(loadConfig()) {
            throw RPCError.applicationError(PrimaryManagerLock.message(
                "\(mode == .explore ? "Explore" : "Ticket") on an item linked to the primary Manager"))
        }
        // MCP mode checks the live Manager before anything is written or
        // stamped, so a refusal leaves the item as it was.
        if let mcp, let manager = liveManager {
            try await MainActor.run {
                _ = try liveTarget(managerID: manager.id, appState: appState, mcp: mcp)
            }
        }
        // The item's agent and workspace (CROW-1387); `agent_kind` /
        // `workspace` params override them for this launch only. A new Manager
        // needs a workspace (CROW-1386): the override, the item's, else
        // `defaults.managerWorkspace`, else refuse. Resolved before the ticket
        // stamp, so a refusal doesn't hold the dispatch window shut.
        let config = loadConfig()
        let launch = try TodoRPC.launchTarget(
            for: item, params: params, config: config, newManager: liveManager == nil)
        let briefItem = mcp.map { markedForBrief(item, caller: $0.caller) } ?? item
        let brief = mode == .explore
            ? TodoRPC.exploreBrief(for: briefItem)
            : TodoRPC.ticketBrief(for: briefItem, workspace: launch.workspace, devRoot: devRoot)

        if let manager = liveManager {
            return try await pointLiveManager(
                manager, item: &item, brief: brief, stamp: rejectIfTicketed, launch: launch,
                config: config, repo: repo, appState: appState, effects: effects, mcp: mcp)
        }

        // Stamp before the slow Manager launch so a second RPC during startup
        // sees the in-flight window. Explore does not stamp.
        if rejectIfTicketed { stampTicketRequest(&item, repo: repo) }

        // Name the session after the item at create time. A follow-up
        // `renameSession` would paste `/rename` into the pane before the
        // agent TUI owns stdin and offset/eat the explore brief (CROW-1237).
        let name = TodoRPC.managerName(from: item.text)
        let sessionID = await effects.createManager(name, launch.agentKind, brief, launch.workspace?.id)

        // `createManagerSession` wrote the brief file and launches the agent
        // with it as argv. Do not paste anything afterwards: a second, offset
        // copy of the brief racing a slow SessionStart is what mangled it
        // (CROW-1327).
        // An SDK Manager (crow#1634) took the brief as its first message:
        // seeded is what its runner acknowledged, not whether a pane came up.
        let path = TodoRPC.explorePromptPath(sessionID: sessionID)
        let runtimeSeeded = await effects.runtimeSeeded(sessionID)
        let seeded: Bool
        if let runtimeSeeded {
            seeded = runtimeSeeded
        } else {
            let delivery = TodoRPC.briefDelivery(
                managerAlive: false,
                briefWritten: FileManager.default.fileExists(atPath: path),
                path: path)
            let paneUp = await effects.managerTerminal(sessionID) != nil
            seeded = delivery == .launchArgv && paneUp
        }
        item.links.append(TodoLink(type: .session, sessionID: sessionID, label: name))
        item.state = .exploring
        item.updatedAt = Date()
        repo.save(item)

        var result: [String: JSONValue] = [
            "todo": TodoRPC.todoJSON(item),
            "session_id": .string(sessionID.uuidString),
            "name": .string(name),
            "seeded": .bool(seeded),
            "workspace_name": launch.workspace.map { .string($0.name) } ?? .null,
        ]
        if !seeded {
            result["warning"] = .string(runtimeSeeded != nil
                ? "The Manager started without its brief (its SDK runner didn't acknowledge it) — open it in the session view, or use `crow todo talk` once it is ready"
                : "The Manager launched without its brief (\(path) was not written or the pane never appeared) — use `crow todo talk` once it is ready")
        }
        if let mcp { result["marked_as"] = .string(markerLabel(mcp.caller)) }
        return result
    }

    /// Re-Explore / Ticket on a live Manager: refresh the brief file and type
    /// only a one-line pointer to it, never the multi-line brief (CROW-1327).
    private static func pointLiveManager(
        _ manager: Session,
        item: inout TodoItem,
        brief: String,
        stamp: Bool,
        launch: TodoRPC.LaunchTarget,
        config: AppConfig,
        repo: TodoRepository,
        appState: AppState,
        effects: Effects,
        mcp: MCP?
    ) async throws -> [String: JSONValue] {
        let existing = manager.id
        let path = TodoRPC.explorePromptPath(sessionID: existing)
        // MCP mode puts the previous brief back if the call is refused after
        // the write: the file is what an earlier pointer told this Manager to
        // read, so a refusal must leave it as it was, like the item.
        let previousBrief = mcp == nil ? nil : BriefFileSnapshot(path: path)
        let delivery = TodoRPC.briefDelivery(
            managerAlive: true, briefWritten: TodoRPC.writeBriefFile(brief, to: path), path: path)
        var seeded = false
        if let mcp {
            do {
                guard case .pointer(let line) = delivery else {
                    throw EngineMCPGuard.Refusal(message: "Crow could not write the brief file (\(path)).")
                }
                // Checked again next to the paste, as `send_prompt` does: the
                // operator may have blocked the Manager, or its agent exited,
                // since the first check. Typed before the ticket stamp, so a
                // refused paste leaves the dispatch window open.
                let target = try await MainActor.run {
                    try liveTarget(managerID: existing, appState: appState, mcp: mcp)
                }
                switch target {
                case .terminal(let terminal):
                    try await MainActor.run {
                        do {
                            try mcp.deliverText(terminal, line)
                        } catch {
                            throw EngineMCPGuard.Refusal(message: "The pointer did not reach the Manager: \(error)")
                        }
                    }
                case .runtime(let router):
                    // One queued turn with a command id (crow#1634).
                    do {
                        try await router.deliver(sessionID: existing, text: line, mode: .queue, origin: .mcp)
                    } catch {
                        throw EngineMCPGuard.Refusal(
                            message: "The pointer did not reach the Manager: \(error.localizedDescription)")
                    }
                }
            } catch {
                previousBrief?.restore()
                throw error
            }
            seeded = true
            if stamp { stampTicketRequest(&item, repo: repo) }
        } else {
            if stamp { stampTicketRequest(&item, repo: repo) }
            if case .pointer(let line) = delivery {
                seeded = await effects.sendLine(existing, line)
            }
        }
        if item.state != .exploring {
            item.state = .exploring
            item.updatedAt = Date()
            repo.save(item)
        }
        var result: [String: JSONValue] = [
            "todo": TodoRPC.todoJSON(item),
            "session_id": .string(existing.uuidString),
            "seeded": .bool(seeded),
        ]
        var warnings: [String] = []
        if !seeded {
            warnings.append(
                "Could not deliver the brief — use `crow todo talk --id \(item.id.uuidString) \"Read and follow the instructions in \(path)\"` once the Manager is ready")
        }
        // Never re-tag the live Manager (tags are immutable); just say so.
        if let mismatch = TodoRPC.existingManagerWarning(
            managerTag: manager.managerWorkspaceTag, launch: launch.workspace, config: config) {
            warnings.append(mismatch)
        }
        if !warnings.isEmpty { result["warning"] = .string(warnings.joined(separator: " ")) }
        if let mcp { result["marked_as"] = .string(markerLabel(mcp.caller)) }
        return result
    }

    /// A brief file's bytes before MCP mode rewrites it, to put back when the
    /// call is refused: the old contents, or no file when there was none.
    struct BriefFileSnapshot {
        let path: String
        let data: Data?

        init(path: String) {
            self.path = path
            self.data = FileManager.default.contents(atPath: path)
        }

        func restore() {
            if let data {
                try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
            } else {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
    }

    /// Where MCP mode writes into a live Manager.
    enum LiveTarget {
        case terminal(SessionTerminal)
        case runtime(AgentInputRouter)
    }

    /// The live Manager's way in, or why MCP mode won't write to it. A
    /// terminal Manager: ``livePane(managerID:appState:mcp:)``. A Manager on
    /// the SDK runtime (crow#1634): the same primary rule (3e) and opt-out
    /// (3d), then the SDK check `send_prompt` uses in place of the pane's
    /// (its runner attached, no approval or question open, no usage limit).
    @MainActor
    static func liveTarget(managerID: UUID, appState: AppState, mcp: MCP) throws -> LiveTarget {
        guard let manager = appState.sessions.first(where: { $0.id == managerID }),
              manager.agentRuntime == .sdk else {
            return .terminal(try livePane(managerID: managerID, appState: appState, mcp: mcp))
        }
        try refuseLiveWrite(manager)
        guard let router = mcp.router else {
            throw EngineMCPGuard.Refusal(message:
                "This item's Manager (\(manager.name)) runs on the SDK runtime, which this Crow process doesn't run.")
        }
        try EngineMCPGuard.runtimeRefusal(session: manager, router: router, tool: "This tool")
        return .runtime(router)
    }

    /// The primary rule (3e) and the operator's opt-out (3d).
    @MainActor
    private static func refuseLiveWrite(_ manager: Session) throws {
        if manager.id == AppState.managerSessionID {
            throw EngineMCPGuard.Refusal(message:
                "This item is linked to the primary Manager, and Crow doesn't type MCP text into it. "
                    + "Explore or Ticket it from Crow instead.")
        }
        if manager.mcpWritesBlocked {
            throw EngineMCPGuard.Refusal(message:
                "The operator has blocked MCP writes to this item's Manager (\(manager.name)). They can unblock it in Crow.")
        }
    }

    /// The live Manager's agent terminal, or why MCP mode won't type into it:
    /// the primary (3e), the operator's opt-out (3d), and the agent owning a
    /// pane that isn't waiting on a prompt (decision 2). Read fresh each call.
    @MainActor
    static func livePane(managerID: UUID, appState: AppState, mcp: MCP) throws -> SessionTerminal {
        if managerID == AppState.managerSessionID {
            throw EngineMCPGuard.Refusal(message:
                "This item is linked to the primary Manager, and Crow doesn't type MCP text into it. "
                    + "Explore or Ticket it from Crow instead.")
        }
        guard let manager = appState.sessions.first(where: { $0.id == managerID }) else {
            throw EngineMCPGuard.Refusal(message: "The item's Manager is gone.")
        }
        if manager.mcpWritesBlocked {
            throw EngineMCPGuard.Refusal(message:
                "The operator has blocked MCP writes to this item's Manager (\(manager.name)). They can unblock it in Crow.")
        }
        let (terminal, _) = try EngineMCPGuard.agentPane(
            session: manager, appState: appState, paneCommands: mcp.paneCommands(), allowWaiting: false)
        return terminal
    }

    /// The item as an MCP-dispatched brief shows it: every free-text field the
    /// brief prints behind the caller's `[via MCP: …] ` marker (3b). That is
    /// the text, the note, and the tags, which the brief joins into one
    /// `Tags:` line, so the first tag carries the marker for the line.
    /// Priority is one of p1–p4 and needs none. The stored item is not changed.
    public static func markedForBrief(_ item: TodoItem, caller: MCPCaller) -> TodoItem {
        var marked = item
        marked.text = MCPRemoteMarker.mark(item.text, caller: caller)
        if !item.note.isEmpty { marked.note = MCPRemoteMarker.mark(item.note, caller: caller) }
        if let first = item.tags.first { marked.tags[0] = MCPRemoteMarker.mark(first, caller: caller) }
        return marked
    }

    static func markerLabel(_ caller: MCPCaller) -> String {
        MCPRemoteMarker.prefix(for: caller).trimmingCharacters(in: .whitespaces)
    }

    private static func requireItem(_ params: [String: JSONValue], repo: TodoRepository) throws -> TodoItem {
        guard let item = repo.find(id: try TodoRPC.decodeID(params)) else {
            throw RPCError.applicationError("Todo not found")
        }
        return item
    }

    private static func stampTicketRequest(_ item: inout TodoItem, repo: TodoRepository) {
        item.ticketRequestedAt = Date()
        item.updatedAt = Date()
        repo.save(item)
    }
}
