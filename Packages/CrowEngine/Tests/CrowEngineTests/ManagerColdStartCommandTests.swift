import Foundation
import Testing
import CrowAntigravity
import CrowClaude
import CrowCodex
import CrowCore
import CrowCursor
import CrowGrok
import CrowMuse
import CrowOpenCode
import CrowPersistence
@testable import CrowEngine

/// CROW-1538: `crowd`'s cold start relaunched Managers from the command saved
/// in `store.json` instead of rebuilding it. A Manager came back blank (no
/// `--resume`), on an old conversation (an outdated `--resume <id>`) or under an
/// old `--name 'Manager 2'`, and the new conversation's hooks then overwrote
/// `harnessConversationID`.
///
/// These tests drive the daemon's cold-start path the way `crowd` boots: a fresh
/// `AppState` seeded verbatim from the store (as `CrowDaemon.reseed` does), then
/// `takeOverTerminalSurfaces()`. No tmux backend is configured in this process,
/// so the cockpit probe reports "gone" and the recreate path runs, but no window
/// is opened. `rebuildAllSurfaces` seeds every window it registers from
/// `appState.terminals`, synchronously, before dispatching; the rows read right
/// after the takeover returns are the commands the relaunch would type.
@MainActor
@Suite("Manager cold-start command rebuild (CROW-1538)", .serialized)
struct ManagerColdStartCommandTests {
    private struct Boot {
        let service: SessionService
        let appState: AppState
        let store: JSONStore
    }

    /// Every harness the Manager builder dispatches to.
    private static func registerAgents() {
        // Claude first keeps it the registry default for other suites.
        AgentRegistry.shared.register(ClaudeCodeAgent())
        AgentRegistry.shared.register(CursorAgent())
        // The stored thread matches this launch's provider, so Codex resumes by id.
        AgentRegistry.shared.register(OpenAICodexAgent(threadProviders: .init(
            recorded: { _ in "openai" }, configured: { "openai" })))
        AgentRegistry.shared.register(OpenCodeAgent())
        AgentRegistry.shared.register(GrokAgent())
        AgentRegistry.shared.register(MuseAgent())
        AgentRegistry.shared.register(AntigravityAgent())
    }

    /// One `crowd` start against the store at `storeDir`: load the store, seed
    /// `AppState` from it verbatim (`CrowDaemon.reseed`), then take over.
    private func coldStart(storeDir: URL) -> Boot {
        let store = JSONStore(directory: storeDir)
        let appState = AppState()
        appState.remoteControlEnabled = true  // so Claude's command carries `--name`
        let data = store.data
        appState.sessions = data.sessions
        for session in data.sessions {
            appState.worktrees[session.id] = data.worktrees.filter { $0.sessionID == session.id }
            appState.terminals[session.id] = data.terminals.filter { $0.sessionID == session.id }
            appState.links[session.id] = data.links.filter { $0.sessionID == session.id }
        }
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        #expect(service.takeOverTerminalSurfaces(), "no live cockpit → recreate + relaunch")
        return Boot(service: service, appState: appState, store: store)
    }

    private func command(_ boot: Boot, _ terminalID: UUID, sessionID: UUID) -> String? {
        boot.appState.terminals(for: sessionID).first(where: { $0.id == terminalID })?.command
    }

    private func storedCommand(_ store: JSONStore, _ terminalID: UUID) -> String? {
        store.data.terminals.first(where: { $0.id == terminalID })?.command
    }

    @Test func coldStartRebuildsStaleManagerCommandsAcrossTwoDaemonStarts() throws {
        Self.registerAgents()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1538-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeDir = root.appendingPathComponent("store")
        let devRoot = root.appendingPathComponent("devroot").path

        // Primary Manager: its saved command resumes an OLD conversation.
        let primary = Session(
            id: AppState.managerSessionID, name: "Manager", kind: .manager,
            agentKind: AppState().agentKind(for: .manager),
            harnessConversationID: "0b4c5a8b-current")
        let primaryTerm = SessionTerminal(
            sessionID: primary.id, name: "Manager", cwd: devRoot,
            command: "claude --resume 'f1aab68f-old' --rc --name 'Manager'")

        // Extra Claude Manager in an isolated identity dir, renamed since its
        // command was saved, which carries no `--resume` at all.
        let extra = Session(
            name: "ios-keyboard-cursor", kind: .manager, agentKind: .claudeCode,
            harnessConversationID: "ses-extra-current")
        let extraCwd = ManagerIdentity.directory(devRoot: devRoot, sessionID: extra.id)
        let extraTerm = SessionTerminal(
            sessionID: extra.id, name: "Manager 2", cwd: extraCwd,
            command: "claude --rc --name 'Manager 2'")

        // Extra Manager that never hooked: no id, so it stays a fresh launch.
        let fresh = Session(name: "Manager 3", kind: .manager, agentKind: .claudeCode)
        let freshTerm = SessionTerminal(
            sessionID: fresh.id, name: "Manager 3", cwd: devRoot,
            command: "claude --resume 'leftover' --rc --name 'Manager 3'")

        // A work session relaunches through `--continue`; its row is not ours.
        let work = Session(name: "crow-1538", kind: .work, agentKind: .claudeCode,
                           harnessConversationID: "work-ses")
        let workTerm = SessionTerminal(
            sessionID: work.id, name: "Claude Code", cwd: root.path,
            command: "claude --continue", isManaged: true)

        JSONStore(directory: storeDir).mutate { data in
            data.sessions = [primary, extra, fresh, work]
            data.terminals = [primaryTerm, extraTerm, freshTerm, workTerm]
        }

        for start in 1...2 {
            let boot = coldStart(storeDir: storeDir)
            let svc = boot.service

            let primaryCmd = try #require(command(boot, primaryTerm.id, sessionID: primary.id))
            #expect(primaryCmd.contains("--resume '0b4c5a8b-current'"), "start \(start)")
            #expect(!primaryCmd.contains("f1aab68f-old"), "start \(start)")
            #expect(primaryCmd == svc.managerCommand(for: primary, cwd: devRoot))

            let extraCmd = try #require(command(boot, extraTerm.id, sessionID: extra.id))
            #expect(extraCmd.contains("--resume 'ses-extra-current'"), "start \(start)")
            #expect(extraCmd.contains("--name 'ios-keyboard-cursor'"), "start \(start)")
            #expect(!extraCmd.contains("Manager 2"), "start \(start)")
            #expect(extraCmd == svc.managerCommand(for: extra, cwd: extraCwd))
            // The isolated identity dir is kept.
            #expect(boot.appState.terminals(for: extra.id).first?.cwd == extraCwd)

            let freshCmd = try #require(command(boot, freshTerm.id, sessionID: fresh.id))
            #expect(!freshCmd.contains("--resume"), "start \(start)")
            #expect(freshCmd.contains("--name 'Manager 3'"))

            // The rebuilt commands are written back, so the store is truthful.
            #expect(storedCommand(boot.store, primaryTerm.id) == primaryCmd)
            #expect(storedCommand(boot.store, extraTerm.id) == extraCmd)
            #expect(storedCommand(boot.store, freshTerm.id) == freshCmd)

            // Work sessions are untouched: the store keeps their row, and the
            // relaunch still goes through `--continue` (the in-memory command
            // is cleared so auto-launch types it, as before CROW-1538).
            #expect(storedCommand(boot.store, workTerm.id) == "claude --continue")
            #expect(command(boot, workTerm.id, sessionID: work.id) == nil)
            #expect(boot.appState.autoLaunchTerminals.contains(workTerm.id))

            // The rebuild never touches the conversation ids.
            let sessions = boot.store.data.sessions
            #expect(sessions.first { $0.id == primary.id }?.harnessConversationID == "0b4c5a8b-current")
            #expect(sessions.first { $0.id == extra.id }?.harnessConversationID == "ses-extra-current")
            #expect(sessions.first { $0.id == fresh.id }?.harnessConversationID == nil)
            #expect(sessions.first { $0.id == work.id }?.harnessConversationID == "work-ses")
        }
    }

    /// The resumed agent's first hook reports the conversation it resumed. That
    /// id is the one the session already holds, so `harnessConversationID`
    /// survives the cold start unchanged. Before CROW-1538 the stale command
    /// started a different conversation, whose id replaced it here.
    @Test func resumedConversationHookLeavesHarnessIdUnchanged() throws {
        Self.registerAgents()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1538-hook-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeDir = root.appendingPathComponent("store")
        let session = Session(
            name: "Manager 2", kind: .manager, agentKind: .claudeCode,
            harnessConversationID: "ses-current")
        let terminal = SessionTerminal(
            sessionID: session.id, name: "Manager 2", cwd: root.path,
            command: "claude --rc --name 'Manager 2'")
        JSONStore(directory: storeDir).mutate { data in
            data.sessions = [session]
            data.terminals = [terminal]
        }

        let boot = coldStart(storeDir: storeDir)
        let launched = try #require(command(boot, terminal.id, sessionID: session.id))
        // The id the relaunched agent resumes, as its SessionStart hook reports it.
        let resumedID = try #require(
            launched.range(of: #"(?<=--resume ')[^']+"#, options: .regularExpression)
                .map { String(launched[$0]) })
        var after = try #require(boot.appState.sessions.first { $0.id == session.id })
        _ = after.recordHarnessConversationID(resumedID)
        #expect(after.harnessConversationID == "ses-current")
    }

    /// Every harness the Manager builder supports: the cold-start row is
    /// exactly what `managerCommand(for:cwd:)` builds from the session, in
    /// that harness's own resume form, and the stale saved string is gone.
    @Test(arguments: [
        AgentKind.claudeCode, .codex, .cursor, .openCode, .grok, .muse, .antigravity,
    ])
    func coldStartUsesTheBuilderForEveryHarness(kind: AgentKind) throws {
        Self.registerAgents()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1538-\(kind.rawValue)-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeDir = root.appendingPathComponent("store")
        let session = Session(
            name: "Explore \(kind.rawValue)", kind: .manager, agentKind: kind,
            harnessConversationID: "conv-\(kind.rawValue)-current")
        let stale = "stale-saved-command --name 'Manager 2'"
        let terminal = SessionTerminal(
            sessionID: session.id, name: "Manager 2", cwd: root.path, command: stale)
        JSONStore(directory: storeDir).mutate { data in
            data.sessions = [session]
            data.terminals = [terminal]
        }

        let boot = coldStart(storeDir: storeDir)
        let launched = try #require(command(boot, terminal.id, sessionID: session.id))
        #expect(launched != stale)
        #expect(launched == boot.service.managerCommand(for: session, cwd: root.path))
        #expect(storedCommand(boot.store, terminal.id) == launched)
        // Each harness's own resume form. Grok (`-c`) and Muse (`resume`) have
        // no by-id flag and resume the last conversation in the (isolated) cwd;
        // Antigravity ignores the id by design.
        let id = "conv-\(kind.rawValue)-current"
        switch kind {
        case .claudeCode, .cursor: #expect(launched.contains("--resume '\(id)'"), "\(launched)")
        case .codex: #expect(launched.contains("resume '\(id)'"), "\(launched)")
        case .openCode: #expect(launched.contains(id), "\(launched)")
        case .grok: #expect(launched.hasSuffix(" -c"), "\(launched)")
        case .muse: #expect(launched.hasSuffix(" resume"), "\(launched)")
        default: break
        }
    }

    /// A Manager row with no command (a plain shell) is not given one.
    @Test func managerShellRowWithoutCommandStaysCommandless() {
        Self.registerAgents()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1538-shell-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeDir = root.appendingPathComponent("store")
        let session = Session(
            name: "Manager 2", kind: .manager, agentKind: .claudeCode,
            harnessConversationID: "ses")
        let shell = SessionTerminal(sessionID: session.id, name: "Shell", cwd: root.path, command: nil)
        JSONStore(directory: storeDir).mutate { data in
            data.sessions = [session]
            data.terminals = [shell]
        }
        let boot = coldStart(storeDir: storeDir)
        #expect(command(boot, shell.id, sessionID: session.id) == nil)
        #expect(storedCommand(boot.store, shell.id) == nil)
    }
}
