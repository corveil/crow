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
        let launches: LaunchRecorder
    }

    /// Records each Manager launch preparation and each folder-trust seed.
    @MainActor
    private final class LaunchRecorder {
        var prepared: [(kind: AgentKind, sessionID: UUID, cwd: String)] = []
        var trusted: [(kind: AgentKind, cwd: String)] = []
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
    ///
    /// Each Manager launch preparation is recorded instead of run, so no test
    /// writes the user's trust stores or MCP bridges or resolves the live
    /// Manager gateway (ADR 0012). With `realLaunchWrites`, the real hook-config
    /// and gateway-env writes run (into the Manager's temp cwd) and only the
    /// folder-trust seed is recorded instead.
    ///
    /// `devRoot` stands in for the live dev-root pointer, so a relocated extra
    /// Manager lands under the test's temp tree. Nil (the default) relocates
    /// nothing. The hook config's `crow` is `fakeCrow(storeDir)`, never the
    /// resolved stable link, so no launch creates or retargets the live
    /// `.claude/bin/crow` or `~/.local/share/crow/bin/crow`.
    private func coldStart(
        storeDir: URL,
        managerKind: AgentKind? = nil,
        realLaunchWrites: Bool = false,
        devRoot: String? = nil
    ) -> Boot {
        let store = JSONStore(directory: storeDir)
        let appState = AppState()
        appState.remoteControlEnabled = true  // so Claude's command carries `--name`
        // The configured Manager agent, as `applyConfigToAppState` sets it
        // before the first takeover.
        if let managerKind { appState.agentsByKind[SessionKind.manager.rawValue] = managerKind }
        let data = store.data
        appState.sessions = data.sessions
        for session in data.sessions {
            appState.worktrees[session.id] = data.worktrees.filter { $0.sessionID == session.id }
            appState.terminals[session.id] = data.terminals.filter { $0.sessionID == session.id }
            appState.links[session.id] = data.links.filter { $0.sessionID == session.id }
        }
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        service.managerDevRoot = { devRoot }
        let crow = Self.fakeCrow(storeDir)
        service.managerCrowBinary = { crow }
        let launches = LaunchRecorder()
        service.managerLaunchPreparer = { [unowned service] session, cwd in
            launches.prepared.append((session.agentKind, session.id, cwd))
            guard realLaunchWrites else { return }
            service.surfaces.prepareManagerLaunch(session, cwd: cwd) { session, cwd in
                launches.trusted.append((session.agentKind, cwd))
            }
        }
        #expect(service.takeOverTerminalSurfaces(), "no live cockpit → recreate + relaunch")
        return Boot(service: service, appState: appState, store: store, launches: launches)
    }

    /// A `crow` path inside the test's temp tree. Nothing is created there:
    /// the hook writers only bake the path into a command.
    private static func fakeCrow(_ storeDir: URL) -> String {
        storeDir.deletingLastPathComponent().appendingPathComponent("bin/crow").path
    }

    /// The `.codex/hooks.json` a Codex Manager launch wrote in `cwd`, as text
    /// with JSON's escaped slashes undone, so paths can be matched.
    private func codexHooks(in cwd: String) -> String? {
        let path = (cwd as NSString).appendingPathComponent(".codex/hooks.json")
        return FileManager.default.contents(atPath: path)
            .flatMap { String(data: $0, encoding: .utf8) }?
            .replacingOccurrences(of: "\\/", with: "/")
    }

    private func command(_ boot: Boot, _ terminalID: UUID, sessionID: UUID) -> String? {
        boot.appState.terminals(for: sessionID).first(where: { $0.id == terminalID })?.command
    }

    private func storedCommand(_ store: JSONStore, _ terminalID: UUID) -> String? {
        store.data.terminals.first(where: { $0.id == terminalID })?.command
    }

    /// crow#2089: a Claude Manager's launch puts its commit trailer in its own
    /// settings file, beside what the operator keeps there.
    @Test func aClaudeManagersLaunchWritesItsCommitTrailer() throws {
        Self.registerAgents()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-2089-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeDir = root.appendingPathComponent("store")
        let cwd = root.appendingPathComponent("devroot")
        try FileManager.default.createDirectory(
            at: cwd.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let settingsURL = cwd.appendingPathComponent(".claude/settings.local.json")
        try Data(#"{"permissions":{"allow":["Bash(ls:*)"]}}"#.utf8).write(to: settingsURL)
        let manager = Session(
            id: AppState.managerSessionID, name: "Manager", kind: .manager, agentKind: .claudeCode)
        let terminal = SessionTerminal(sessionID: manager.id, name: "Manager", cwd: cwd.path, command: "claude")
        JSONStore(directory: storeDir).mutate { data in
            data.sessions = [manager]
            data.terminals = [terminal]
        }
        _ = coldStart(storeDir: storeDir, managerKind: .claudeCode, realLaunchWrites: true)
        let settings = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        let attribution = try #require(settings["attribution"] as? [String: Any])
        #expect((attribution["commit"] as? String)?.contains("Crow-Session: \(manager.id.uuidString)") == true)
        #expect(settings["permissions"] != nil && settings["hooks"] != nil)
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
        // Its row predates CROW-1281 and still shares the dev root.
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

        let freshCwd = ManagerIdentity.directory(devRoot: devRoot, sessionID: fresh.id)

        for start in 1...2 {
            let boot = coldStart(storeDir: storeDir, devRoot: devRoot)
            let svc = boot.service

            let primaryCmd = try #require(command(boot, primaryTerm.id, sessionID: primary.id))
            #expect(primaryCmd.contains("--resume '0b4c5a8b-current'"), "start \(start)")
            #expect(!primaryCmd.contains("f1aab68f-old"), "start \(start)")
            #expect(primaryCmd == svc.managerCommand(for: primary, cwd: devRoot, devRoot: devRoot))
            // The primary stays in the dev root.
            #expect(boot.appState.terminals(for: primary.id).first?.cwd == devRoot)

            let extraCmd = try #require(command(boot, extraTerm.id, sessionID: extra.id))
            #expect(extraCmd.contains("--resume 'ses-extra-current'"), "start \(start)")
            #expect(extraCmd.contains("--name 'ios-keyboard-cursor'"), "start \(start)")
            #expect(!extraCmd.contains("Manager 2"), "start \(start)")
            #expect(extraCmd == svc.managerCommand(for: extra, cwd: extraCwd, devRoot: devRoot))
            #expect(extraCmd.contains("--add-dir="), "start \(start)")
            // The isolated identity dir is kept.
            #expect(boot.appState.terminals(for: extra.id).first?.cwd == extraCwd)

            let freshCmd = try #require(command(boot, freshTerm.id, sessionID: fresh.id))
            #expect(!freshCmd.contains("--resume"), "start \(start)")
            #expect(freshCmd.contains("--name 'Manager 3'"))
            // The extra still at the shared dev root moves into its own identity
            // dir before anything is written or launched there (CROW-1281), and
            // the move is persisted, so start 2 finds it already isolated.
            #expect(boot.appState.terminals(for: fresh.id).first?.cwd == freshCwd, "start \(start)")
            #expect(boot.store.data.terminals.first { $0.id == freshTerm.id }?.cwd == freshCwd)
            #expect(freshCmd == svc.managerCommand(for: fresh, cwd: freshCwd, devRoot: devRoot))
            #expect(freshCmd.contains("--add-dir="), "start \(start)")
            #expect(FileManager.default.fileExists(
                atPath: (freshCwd as NSString).appendingPathComponent("CLAUDE.crow.md")))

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

            // Each Manager that runs an agent got its launch writes once, in its
            // own cwd, before relaunch; the work session got none.
            let prepared = boot.launches.prepared
            #expect(prepared.count == 3)
            #expect(Set(prepared.map(\.sessionID)) == [primary.id, extra.id, fresh.id])
            #expect(prepared.first { $0.sessionID == primary.id }?.cwd == devRoot)
            #expect(prepared.first { $0.sessionID == extra.id }?.cwd == extraCwd)
            #expect(prepared.first { $0.sessionID == fresh.id }?.cwd == freshCwd)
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

    /// The primary Manager's agent was switched in Settings (Claude → Codex)
    /// while `crowd` was down. The cold start relaunches Codex, and runs
    /// Codex's launch writes first: Codex compat-loads
    /// `.claude/settings.local.json`, so the previous Claude Manager's gateway
    /// bearer is cleared from it, Codex's hook config is installed, and Codex's
    /// folder trust is seeded (#861, CROW-1538 review). Only the trust seed is
    /// stubbed; the hook and gateway writes are real, into the temp dev root.
    @Test func primaryKindSwitchRunsTheNewAgentsLaunchWritesBeforeRelaunch() throws {
        Self.registerAgents()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1538-switch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeDir = root.appendingPathComponent("store")
        let devRoot = root.appendingPathComponent("devroot")
        let claudeDir = devRoot.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        let settingsURL = claudeDir.appendingPathComponent("settings.local.json")
        // What the previous Claude Manager's launch left behind (fake key).
        let leftover: [String: Any] = [
            "env": [
                "ANTHROPIC_BASE_URL": "https://gateway.invalid",
                "ANTHROPIC_CUSTOM_HEADERS": "Authorization: Bearer sk-citadel-TESTTESTTEST",
            ],
            "permissions": ["allow": ["Bash(ls:*)"]],
        ]
        try JSONSerialization.data(withJSONObject: leftover).write(to: settingsURL)

        let primary = Session(
            id: AppState.managerSessionID, name: "Manager", kind: .manager,
            agentKind: .claudeCode, harnessConversationID: "claude-ses")
        let terminal = SessionTerminal(
            sessionID: primary.id, name: "Manager", cwd: devRoot.path,
            command: "claude --resume 'claude-ses' --rc --name 'Manager'")
        JSONStore(directory: storeDir).mutate { data in
            data.sessions = [primary]
            data.terminals = [terminal]
        }

        let boot = coldStart(storeDir: storeDir, managerKind: .codex, realLaunchWrites: true)

        // The writes ran for the agent that starts, in the Manager's cwd.
        let prepared = try #require(boot.launches.prepared.count == 1 ? boot.launches.prepared.first : nil)
        #expect(prepared.kind == .codex)
        #expect(prepared.cwd == devRoot.path)
        let trusted = try #require(boot.launches.trusted.count == 1 ? boot.launches.trusted.first : nil)
        #expect(trusted.kind == .codex)
        #expect(trusted.cwd == devRoot.path)

        // The Claude gateway bearer is gone; the user's own settings stay.
        let settings = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        let env = settings["env"] as? [String: Any] ?? [:]
        #expect(env["ANTHROPIC_CUSTOM_HEADERS"] == nil)
        #expect(env["ANTHROPIC_BASE_URL"] == nil)
        #expect(settings["permissions"] != nil)

        // Codex's hook config was written for real, against the test's `crow`.
        let hooks = try #require(codexHooks(in: devRoot.path))
        #expect(hooks.contains(Self.fakeCrow(storeDir)))

        // The registered command is Codex's, fresh: switching kinds drops the
        // Claude conversation id, which Codex cannot resume.
        let reconciled = try #require(boot.appState.sessions.first { $0.id == primary.id })
        #expect(reconciled.agentKind == .codex)
        #expect(reconciled.harnessConversationID == nil)
        let launched = try #require(command(boot, terminal.id, sessionID: primary.id))
        #expect(launched == boot.service.managerCommand(for: reconciled, cwd: devRoot.path))
        #expect(!launched.contains("claude"))
        #expect(!launched.contains("resume"))
        #expect(storedCommand(boot.store, terminal.id) == launched)
        let stored = try #require(boot.store.data.sessions.first { $0.id == primary.id })
        #expect(stored.agentKind == .codex)
        #expect(stored.harnessConversationID == nil)
    }

    /// An extra Manager whose stored cwd is still the shared dev root moves into
    /// its identity directory before its launch writes run (CROW-1281). Without
    /// that, a Codex extra's hook config and gateway-env clear would land in
    /// the primary's `.claude/settings.local.json`, last writer wins (ADR 0028).
    @Test func sharedCwdExtraManagerIsRelocatedBeforeItsLaunchWrites() throws {
        Self.registerAgents()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1538-shared-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeDir = root.appendingPathComponent("store")
        let devRoot = root.appendingPathComponent("devroot")
        let claudeDir = devRoot.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        // The primary Claude Manager's own settings in the shared root (fake key).
        let settingsURL = claudeDir.appendingPathComponent("settings.local.json")
        let primarySettings: [String: Any] = [
            "env": [
                "ANTHROPIC_BASE_URL": "https://gateway.invalid",
                "ANTHROPIC_CUSTOM_HEADERS": "Authorization: Bearer sk-citadel-TESTTESTTEST",
            ],
            "permissions": ["allow": ["Bash(ls:*)"]],
        ]
        try JSONSerialization.data(withJSONObject: primarySettings).write(to: settingsURL)
        let before = try Data(contentsOf: settingsURL)

        let extra = Session(
            name: "codex-helper", kind: .manager, agentKind: .codex,
            harnessConversationID: "codex-thread")
        let terminal = SessionTerminal(
            sessionID: extra.id, name: "Manager 2", cwd: devRoot.path,
            command: "codex --stale")
        JSONStore(directory: storeDir).mutate { data in
            data.sessions = [extra]
            data.terminals = [terminal]
        }

        let boot = coldStart(
            storeDir: storeDir, managerKind: .claudeCode, realLaunchWrites: true,
            devRoot: devRoot.path)
        let isolated = ManagerIdentity.directory(devRoot: devRoot.path, sessionID: extra.id)

        // The writes ran in the identity dir, for the extra's own kind.
        let prepared = try #require(boot.launches.prepared.count == 1 ? boot.launches.prepared.first : nil)
        #expect(prepared.kind == .codex)
        #expect(prepared.cwd == isolated)
        let trusted = try #require(boot.launches.trusted.count == 1 ? boot.launches.trusted.first : nil)
        #expect(trusted.cwd == isolated)

        // The shared root's settings are byte-for-byte the primary's, and no
        // Codex hook config was written there.
        #expect(try Data(contentsOf: settingsURL) == before)
        #expect(!FileManager.default.fileExists(atPath: devRoot.appendingPathComponent(".codex").path))
        // The hook config went to the identity dir, against the test's `crow`.
        let hooks = try #require(codexHooks(in: isolated))
        #expect(hooks.contains(Self.fakeCrow(storeDir)))
        #expect(hooks.contains(extra.id.uuidString))

        // The relaunch runs in the identity dir, and the move is persisted.
        #expect(boot.appState.terminals(for: extra.id).first?.cwd == isolated)
        #expect(boot.store.data.terminals.first { $0.id == terminal.id }?.cwd == isolated)
        let launched = try #require(command(boot, terminal.id, sessionID: extra.id))
        #expect(launched == boot.service.managerCommand(for: extra, cwd: isolated, devRoot: devRoot.path))
        #expect(storedCommand(boot.store, terminal.id) == launched)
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
