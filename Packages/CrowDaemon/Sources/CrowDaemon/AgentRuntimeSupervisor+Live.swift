import CrowAntigravity
import CrowClaude
import CrowCodex
import CrowCore
import CrowEngine
import CrowGrok
import CrowOpenCode
import CrowPersistence
import Foundation

// crowd's wiring of the SDK runtime supervisor (crow#1618): its view of the
// sessions, and the host tools a runner starts with.

extension AgentRuntimeSupervisor.Sessions {
    static func live(
        appState: AppState,
        store: JSONStore,
        sessionService: SessionService?,
        telemetryPort: UInt16?,
        devRoot: String,
        eventHub: EventHub,
        autoRespond: AutoRespondCoordinator? = nil,
        agentEvents: AgentEventHub? = nil,
        agentEventStore: AgentEventStore? = nil
    ) -> Self {
        Self(
            session: { id in await MainActor.run { appState.sessions.first { $0.id == id } } },
            all: { await MainActor.run { appState.sessions } },
            flagEnabled: {
                let root = ConfigStore.loadDevRoot() ?? devRoot
                return ConfigStore.loadConfig(devRoot: root)?.sdkRuntime.enabled ?? false
            },
            coderViewAutoPermissionMode: { await MainActor.run { appState.coderViewAutoPermissionMode } },
            reviewAutoPermissionMode: { await MainActor.run { appState.reviewAutoPermissionMode } },
            managerAutoPermissionMode: { await MainActor.run { appState.managerAutoPermissionMode } },
            promptSuggestions: {
                // Read afresh per start, like the flag (#1734).
                let root = ConfigStore.loadDevRoot() ?? devRoot
                return ConfigStore.loadConfig(devRoot: root)?.sdkRuntime.promptSuggestions ?? true
            },
            runsWithoutAsking: { session in
                // Read afresh too: a choice just turned off never starts a
                // session without asking (crow#2039). No config is no choice.
                let root = ConfigStore.loadDevRoot() ?? devRoot
                return ConfigStore.loadConfig(devRoot: root)?.sdkRuntime
                    .runsWithoutAsking(agent: session.agentKind, kind: session.kind) ?? false
            },
            terminalAgent: { id in
                // A work session's agent runs in its managed terminal; a
                // Manager's in the terminal whose command is the agent
                // (`isAgentSurface`, crow#1634).
                let managed = await MainActor.run { () -> [UUID] in
                    let session = appState.sessions.first { $0.id == id }
                    return (appState.terminals[id] ?? []).filter { $0.isAgentSurface(session: session) }.map(\.id)
                }
                guard !managed.isEmpty else { return .none }
                // A read can fail for a moment (a tmux call that timed out): try once more.
                var commands = await MainActor.run { TerminalRouter.paneCurrentCommands() }
                if commands == nil {
                    try? await Task.sleep(for: .milliseconds(250))
                    commands = await MainActor.run { TerminalRouter.paneCurrentCommands() }
                }
                guard let commands else { return .unknown }
                let live = managed.contains { terminal in
                    commands[terminal].map { !AgentReadiness.paneIsShell($0) } ?? false
                }
                return live ? .live : .none
            },
            prepareLaunch: { id in
                await MainActor.run { sessionService?.prepareAgentRuntimeLaunch(sessionID: id) }
            },
            additionalDirectories: { id in
                await MainActor.run { sessionService?.agentRuntimeAdditionalDirectories(sessionID: id) ?? [] }
            },
            environment: { id in
                await MainActor.run {
                    guard let session = appState.sessions.first(where: { $0.id == id }) else {
                        return ShellEnvironment.shared.env
                    }
                    var env = AgentRuntimeEnvironment.build(
                        session: session, sessionService: sessionService, telemetryPort: telemetryPort)
                    // A review's runner reads no settings from its clone, so
                    // its gateway headers come in here (#1635). A Codex
                    // runner's gateway key does too (crow#1872), and an
                    // OpenCode (crow#2037) or Grok Build (crow#2042) runner's.
                    sessionService?.applyReviewRunnerGateway(&env, sessionID: id)
                    sessionService?.applyCodexRunnerGateway(&env, sessionID: id)
                    sessionService?.applyRelayRunnerGateway(&env, sessionID: id)
                    return env
                }
            },
            startRefusal: { id, environment in
                await MainActor.run {
                    sessionService?.relayGatewayRefusal(sessionID: id, environment: environment)
                }
            },
            startOptions: { id in
                await MainActor.run { sessionService?.agentRuntimeStartOptions(sessionID: id) ?? [:] }
            },
            recordConversationID: { id, conversation, harness in
                // The same write a SessionStart hook makes (`hook-event`), for
                // a runner of the agent the session runs now (crow#1875).
                await MainActor.run {
                    // Log sync finds Antigravity's transcripts by this map alone
                    // (crow#2044): its own hooks, which fill it for a terminal
                    // session, are off here. Also for a conversation the
                    // session has already, whose map may be gone.
                    if harness == .antigravity, let worktree = appState.primaryWorktree(for: id) {
                        AntigravityConversationMap.record(
                            conversationID: conversation, worktreePath: worktree.worktreePath)
                    }
                    guard let idx = appState.sessions.firstIndex(where: { $0.id == id }),
                          appState.sessions[idx].recordHarnessConversationID(conversation, from: harness) else { return }
                    let updated = appState.sessions[idx]
                    store.mutate { data in
                        if let i = data.sessions.firstIndex(where: { $0.id == id }) {
                            data.sessions[i].harnessConversationID = updated.harnessConversationID
                            data.sessions[i].harnessConversationHistory = updated.harnessConversationHistory
                        }
                    }
                }
            },
            setPermissionMode: { id, mode in
                await MainActor.run {
                    guard let idx = appState.sessions.firstIndex(where: { $0.id == id }) else { return }
                    appState.sessions[idx].agentPermissionMode = mode
                    store.mutate { data in
                        if let i = data.sessions.firstIndex(where: { $0.id == id }) {
                            data.sessions[i].agentPermissionMode = mode
                        }
                    }
                }
            },
            setModelAndEffort: { id, model, effort in
                await MainActor.run {
                    guard let idx = appState.sessions.firstIndex(where: { $0.id == id }) else { return }
                    guard model != nil || effort != nil else { return }
                    appState.sessions[idx].chooseAgentOptions(model: model, effort: effort)
                    let updated = appState.sessions[idx]
                    store.mutate { data in
                        if let i = data.sessions.firstIndex(where: { $0.id == id }) {
                            data.sessions[i].agentModel = updated.agentModel
                            data.sessions[i].agentEffort = updated.agentEffort
                            data.sessions[i].agentOptionsAgentKind = updated.agentOptionsAgentKind
                        }
                    }
                }
            },
            turnCompleted: { id, status in
                // The message queue sends its head, or holds (crow#1631).
                await sessionService?.agentTurnEnded(sessionID: id, status: status)
            },
            fallBackToTerminal: { id in
                let notice: String? = await MainActor.run {
                    if let sessionService {
                        // The terminal half of a runtime switch (crow#1624): a
                        // managed terminal that resumes the conversation by id,
                        // or the notice for a session that didn't get one
                        // (crow#1635, crow#1874).
                        return sessionService.fallBackToTerminalRuntime(sessionID: id)
                    }
                    guard let idx = appState.sessions.firstIndex(where: { $0.id == id }) else { return nil }
                    // With no session service there is no review clone prep
                    // (crow#1635), so a review stays on the SDK.
                    if appState.sessions[idx].kind == .review {
                        return "Crow couldn't make this review's clone safe for a terminal agent here, so the "
                            + "review stays on the SDK runtime, stopped."
                    }
                    appState.sessions[idx].agentRuntime = .terminal
                    appState.sessions[idx].resumeByID = true
                    store.mutate { data in
                        if let i = data.sessions.firstIndex(where: { $0.id == id }) {
                            data.sessions[i].agentRuntime = .terminal
                            data.sessions[i].resumeByID = true
                        }
                    }
                    return nil
                }
                await eventHub.broadcast()
                return notice
            },
            notifyFallback: { id, body in
                let name = await MainActor.run { appState.sessions.first { $0.id == id }?.name ?? "session" }
                await eventHub.broadcastNotification(
                    event: .agentRuntimeFallback, key: id.uuidString,
                    title: "SDK runtime fell back — \(name)", body: body)
            },
            statusChanged: { id in
                // A session the flag-off reconciler waits on may be idle now,
                // and a queued message may be able to go (crow#1631).
                guard let sessionService else { return }
                await sessionService.agentRunnerStatusChanged(sessionID: id)
                await sessionService.agentQueue?.pump(id)
            },
            autoRespondKeepsRunner: { id in
                await MainActor.run { autoRespond?.keepsRunnerUp(sessionID: id) ?? false }
            },
            viewers: { id in await agentEvents?.subscriberCount(session: id) ?? 0 },
            setParked: { id, at in
                await MainActor.run {
                    guard let idx = appState.sessions.firstIndex(where: { $0.id == id }),
                          appState.sessions[idx].agentParkedAt != at else { return }
                    appState.sessions[idx].agentParkedAt = at
                    store.mutate { data in
                        if let i = data.sessions.firstIndex(where: { $0.id == id }) {
                            data.sessions[i].agentParkedAt = at
                        }
                    }
                }
            },
            setCrashStopped: { id, at in
                await MainActor.run {
                    guard let idx = appState.sessions.firstIndex(where: { $0.id == id }),
                          appState.sessions[idx].agentCrashStoppedAt != at else { return }
                    appState.sessions[idx].agentCrashStoppedAt = at
                    store.mutate { data in
                        if let i = data.sessions.firstIndex(where: { $0.id == id }) {
                            data.sessions[i].agentCrashStoppedAt = at
                        }
                    }
                }
            },
            scheduleCalls: { id in
                guard let agentEventStore else { return [] }
                let items = (try? await agentEventStore.toolCalls(
                    session: id, named: AgentArmedSchedules.toolNames)) ?? []
                return items.compactMap(AgentArmedSchedules.Call.init(item:))
            })
    }
}

extension AgentRuntimeSupervisor {
    /// Node, the harness's binary (Claude Code's, Codex's (crow#1872),
    /// OpenCode's (crow#2037), Grok Build's (crow#2042) or Antigravity's
    /// (crow#2044)) and the bundle, once the host check passes for
    /// that harness. A refusal names what is missing. A harness this crowd
    /// doesn't know is refused, never started as Claude Code.
    static func liveTools(
        status service: AgentRuntimeStatusService, harness: AgentRuntimeHarness
    ) async -> Result<Tools, AgentRuntimeError> {
        let status = await service.status()
        guard status.ready(for: harness) else {
            // Claude's refusal reads as before crow#1872; another harness's
            // names it, and may be the runner's to start rather than the host's.
            let lead = harness == .claude
                ? "The SDK runtime can't run on this host: " : "The SDK runtime can't start \(harness.rawValue) here: "
            return .failure(.refused(lead + status.problems(for: harness).joined(separator: " ")))
        }
        let bundle: AgentRuntimeBundle
        switch AgentRuntimeBundle.load() {
        case .success(let loaded): bundle = loaded
        case .failure(let error): return .failure(.refused("The SDK runtime bundle can't be used: \(error)"))
        }
        guard FileManager.default.fileExists(atPath: bundle.runnerScript.path) else {
            return .failure(.refused(
                "The SDK runtime bundle has no \(AgentRuntimeBundle.runnerScriptName). Rebuild it: scripts/build-agent-runtime.sh"))
        }
        guard let node = AgentRuntimeStatusService.Host.liveNode() else {
            return .failure(.refused("No node to run the SDK runtime with."))
        }
        switch harness {
        case .codex:
            guard let codex = OpenAICodexAgent().launchBinary() else {
                return .failure(.refused("No codex for the SDK runtime to start."))
            }
            return .success(Tools(
                nodePath: node, binaryPath: codex, bundle: bundle,
                nodeVersion: status.node.version, binaryVersion: status.codex.version, harness: .codex))
        case .opencode:
            guard let opencode = OpenCodeAgent().launchBinary() else {
                return .failure(.refused("No opencode for the SDK runtime to start."))
            }
            return .success(Tools(
                nodePath: node, binaryPath: opencode, bundle: bundle,
                nodeVersion: status.node.version, binaryVersion: status.opencode.version, harness: .opencode))
        case .grok:
            guard let grok = GrokAgent().launchBinary() else {
                return .failure(.refused("No grok for the SDK runtime to start."))
            }
            return .success(Tools(
                nodePath: node, binaryPath: grok, bundle: bundle,
                nodeVersion: status.node.version, binaryVersion: status.grok.version, harness: .grok))
        case .antigravity:
            guard let agy = AntigravityAgent().launchBinary() else {
                return .failure(.refused("No agy for the SDK runtime to start."))
            }
            return .success(Tools(
                nodePath: node, binaryPath: agy, bundle: bundle,
                nodeVersion: status.node.version, binaryVersion: status.antigravity.version, harness: .antigravity))
        case .unknown(let name):
            return .failure(.refused("The SDK runtime doesn't run \(name)."))
        case .claude:
            guard let claude = ClaudeCodeAgent().launchBinary() else {
                return .failure(.refused("No claude for the SDK runtime to start."))
            }
            return .success(Tools(
                nodePath: node, binaryPath: claude, bundle: bundle,
                nodeVersion: status.node.version, binaryVersion: status.claude.version, harness: .claude))
        }
    }
}

extension AgentRuntimeRecovery.Environment {
    /// crowd's view for restart recovery (crow#1625): the session from
    /// `AppState`, and the SDK runtime settings read afresh from config.json on
    /// each decision, like the supervisor's flag.
    static func live(devRoot: String, appState: AppState) -> Self {
        @Sendable func settings() -> SDKRuntimeSettings? {
            ConfigStore.loadConfig(devRoot: ConfigStore.loadDevRoot() ?? devRoot)?.sdkRuntime
        }
        return Self(
            session: { id in await MainActor.run { appState.sessions.first { $0.id == id } } },
            flagEnabled: { settings()?.enabled ?? false },
            continueAfterRestart: { settings()?.continueAfterRestart ?? true },
            log: { CrowLog.info("[crowd] \($0)") })
    }
}
