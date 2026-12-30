import CrowAntigravity
import CrowClaude
import CrowCodex
import CrowCore
import CrowEngine
import CrowGit
import CrowIPC
import CrowGrok
import CrowOpenCode
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// crow#1622: a work session's runtime is chosen when it is created, and
/// `start-agent` starts an SDK session's runner with its first prompt.
@Suite("SDK session launch: new-session --runtime and start-agent")
struct SDKSessionLaunchTests {

    // MARK: - new-session

    /// A dev root of its own, with `config.json` holding `sdkRuntime` (or none).
    private func devRoot(_ sdkRuntime: SDKRuntimeSettings?) throws -> String {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-1622-\(UUID().uuidString.prefix(8))").path
        if let sdkRuntime {
            var config = AppConfig()
            config.sdkRuntime = sdkRuntime
            try ConfigStore.saveConfig(config, devRoot: root)
        } else {
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        }
        return root
    }

    private struct Harness {
        let appState: AppState
        let store: JSONStore
        let router: CommandRouter

        func create(_ params: [String: JSONValue]) async -> JSONRPCResponse {
            var all = params
            if all["name"] == nil { all["name"] = .string("s") }
            return await router.handle(request: JSONRPCRequest(id: 1, method: "new-session", params: all))
        }

        @MainActor var sessions: [Session] { appState.sessions }
        var stored: [Session] { store.data.sessions }
    }

    @MainActor
    /// `hostCheck`: this host's runtime check (crow#1872), which `new-session`
    /// asks before it puts a Codex session on the SDK. None: no check, so
    /// Codex stays in a terminal.
    private func harness(
        _ sdkRuntime: SDKRuntimeSettings?, defaultAgent: AgentKind = .claudeCode,
        hostCheck: AgentRuntimeStatusService? = nil
    ) throws -> Harness {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let appState = AppState()
        appState.defaultAgentKind = defaultAgent
        let store = JSONStore.temporary()
        let router = makeCommandRouter(
            appState: appState, store: store, git: GitManager(), devRoot: try devRoot(sdkRuntime), cockpit: nil,
            agentRuntimeStatus: hostCheck)
        return Harness(appState: appState, store: store, router: router)
    }

    private static let on = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk])

    /// A host check over a fake host (crow#1872 review): Node and Claude Code
    /// pass, the bundle's runner starts `runs`, and `codex` reports
    /// `codexVersion` (nil: not installed). Runs nothing.
    private static func hostCheck(
        runs: [String]? = ["claude", "codex"], codexVersion: String? = "0.171.0", opencodeVersion: String? = nil,
        grokVersion: String? = nil, antigravityVersion: String? = nil
    ) -> AgentRuntimeStatusService {
        let bundle = AgentRuntimeBundle(
            directory: URL(fileURLWithPath: "/crowd/agent-runtime"),
            versions: AgentRuntimeVersions(
                protocolVersion: AgentRuntimeBundle.protocolVersion, sdkVersion: "0.3.348",
                claudeCodeVersion: "2.1.348", nodeMin: "18.14.0", harnesses: runs))
        return AgentRuntimeStatusService(host: .init(
            loadBundle: { .success(bundle) },
            findNode: { "/usr/local/bin/node" },
            findClaude: { "/usr/local/bin/claude" },
            findCodex: { codexVersion == nil ? nil : "/usr/local/bin/codex" },
            run: { binary, _, _ in
                switch (binary as NSString).lastPathComponent {
                case "node": return "v22.11.0\n"
                case "codex": return "codex-cli \(codexVersion ?? "")\n"
                case "opencode": return "opencode v\(opencodeVersion ?? "")\n"
                case "grok": return "grok \(grokVersion ?? "")\n"
                case "agy": return "\(antigravityVersion ?? "")\n"
                default: return "2.1.348 (Claude Code)\n"
                }
            },
            findOpencode: { opencodeVersion == nil ? nil : "/usr/local/bin/opencode" },
            findGrok: { grokVersion == nil ? nil : "/usr/local/bin/grok" },
            findAntigravity: { antigravityVersion == nil ? nil : "/usr/local/bin/agy" }), log: { _ in })
    }

    @Test("an explicit runtime wins, and the result and the stored session carry it")
    func explicitRuntime() async throws {
        let h = try await harness(SDKRuntimeSettings(enabled: true))
        let sdk = await h.create(["runtime": .string("sdk"), "agent_kind": .string("claude-code")])
        #expect(sdk.error == nil)
        #expect(sdk.result?["agent_runtime"] == .string("sdk"))
        #expect(sdk.result?["agent_kind"] == .string("claude-code"))
        let id = try #require(sdk.result?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        #expect(await h.sessions.first { $0.id == id }?.agentRuntime == .sdk)
        #expect(h.stored.first { $0.id == id }?.agentRuntime == .sdk)

        // Explicit terminal beats an SDK default.
        let h2 = try await harness(Self.on)
        let terminal = await h2.create(["runtime": .string("terminal")])
        #expect(terminal.result?["agent_runtime"] == .string("terminal"))
    }

    @Test("the model, effort and mode are kept with an SDK session, and refused for a terminal one (crow#1988)")
    func startChoice() async throws {
        let options: [String: JSONValue] = [
            "model": .string("opus"), "effort": .string("high"), "permission_mode": .string("acceptEdits"),
        ]
        let h = try await harness(Self.on)
        let made = await h.create(options)
        #expect(made.error == nil, "\(made.error?.message ?? "")")
        let id = try #require(made.result?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let session = try #require(h.stored.first { $0.id == id })
        #expect(session.currentAgentModel == "opus")
        #expect(session.currentAgentEffort == "high")
        #expect(session.agentPermissionMode == "acceptEdits")

        let refused = await h.create(options.merging(["runtime": .string("terminal")]) { a, _ in a })
        #expect(refused.error?.message.contains("need the SDK runtime") == true)
        #expect(h.stored.count == 1)
    }

    @Test("with no runtime, the config default applies only to an agent the SDK runs, and never fails a create")
    func configDefault() async throws {
        let claude = try await harness(Self.on)
        #expect(await claude.create([:]).result?["agent_runtime"] == .string("sdk"))

        // A Codex work session takes the default (crow#1872) when this host
        // can start Codex on the SDK: the runner starts it (crow#1870) and
        // its `codex` passes...
        let codex = try await harness(Self.on, defaultAgent: .codex, hostCheck: Self.hostCheck())
        let codexSession = await codex.create([:])
        #expect(codexSession.error == nil)
        #expect(codexSession.result?["agent_kind"] == .string("codex"))
        #expect(codexSession.result?["agent_runtime"] == .string("sdk"))

        // ...and stays in a terminal otherwise: the default never moves a
        // Codex session to a runtime that can't start it (crow#1872 review).
        let held: [(String, AgentRuntimeStatusService?)] = [
            ("a runner that starts Claude only", Self.hostCheck(runs: nil)),
            ("a Codex below the floor", Self.hostCheck(codexVersion: "0.166.0")),
            ("no Codex", Self.hostCheck(codexVersion: nil)),
            ("no host check", nil),
        ]
        for (label, check) in held {
            let h = try await harness(Self.on, defaultAgent: .codex, hostCheck: check)
            let kept = await h.create([:])
            #expect(kept.error == nil, "\(label)")
            #expect(kept.result?["agent_kind"] == .string("codex"), "\(label)")
            #expect(kept.result?["agent_runtime"] == .string("terminal"), "\(label)")
        }
        // Claude Code takes the default whatever the host check says.
        let claudeOnOld = try await harness(Self.on, hostCheck: Self.hostCheck(runs: nil, codexVersion: "0.166.0"))
        #expect(await claudeOnOld.create([:]).result?["agent_runtime"] == .string("sdk"))

        // Another agent falls back to the terminal instead of failing.
        let cursor = try await harness(Self.on, defaultAgent: .cursor)
        let fallback = await cursor.create([:])
        #expect(fallback.error == nil)
        #expect(fallback.result?["agent_kind"] == .string("cursor"))
        #expect(fallback.result?["agent_runtime"] == .string("terminal"))

        // Flag off, or no config at all: terminal.
        let off = try await harness(SDKRuntimeSettings(enabled: false, byKind: ["work": .sdk]))
        #expect(await off.create([:]).result?["agent_runtime"] == .string("terminal"))
        let none = try await harness(nil)
        #expect(await none.create([:]).result?["agent_runtime"] == .string("terminal"))
    }

    @Test("an explicit sdk is refused, and no session created, when the flag is off")
    func refusedFlagOff() async throws {
        let h = try await harness(SDKRuntimeSettings(enabled: false, byKind: ["work": .sdk]))
        let response = await h.create(["runtime": .string("sdk")])
        #expect(response.error?.message == "The SDK runtime is off: crow agents set --sdk-runtime true")
        #expect(await h.sessions.isEmpty)
        #expect(h.stored.isEmpty)
    }

    @Test("an explicit sdk is refused, and no session created, for an agent the runtime doesn't run")
    func refusedOtherAgent() async throws {
        let h = try await harness(Self.on, defaultAgent: .cursor)
        let response = await h.create(["runtime": .string("sdk")])
        #expect(response.error?.message.hasPrefix("The SDK runtime runs Claude Code, Codex, OpenCode, Grok Build and Antigravity only") == true)
        #expect(await h.sessions.isEmpty)
        #expect(h.stored.isEmpty)
    }

    /// crow#1872: `crow new-session --runtime sdk --agent codex`.
    @Test("an explicit sdk with the Codex agent creates a Codex SDK work session")
    func explicitCodex() async throws {
        AgentRegistry.shared.register(OpenAICodexAgent())
        let h = try await harness(SDKRuntimeSettings(enabled: true), hostCheck: Self.hostCheck())
        let response = await h.create(["runtime": .string("sdk"), "agent_kind": .string("codex")])
        #expect(response.error == nil)
        #expect(response.result?["agent_kind"] == .string("codex"))
        #expect(response.result?["agent_runtime"] == .string("sdk"))
        let id = try #require(response.result?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let stored = try #require(h.stored.first { $0.id == id })
        #expect(stored.agentKind == .codex && stored.agentRuntime == .sdk)
    }

    /// crow#1872 review: on a host that can't start Codex on the SDK, an
    /// explicit `--runtime sdk --agent codex` is refused, with the host
    /// check's reason, before a session exists.
    @Test("an explicit sdk with Codex is refused, and no session created, when this host can't start Codex")
    func explicitCodexRefusedByTheHost() async throws {
        AgentRegistry.shared.register(OpenAICodexAgent())
        let cases: [(AgentRuntimeStatusService, String)] = [
            (Self.hostCheck(runs: nil),
             "The SDK runtime can't start codex here: This Crow's SDK runtime runner can't start codex (it runs claude). "
                + "Create the session with --runtime terminal."),
            (Self.hostCheck(codexVersion: "0.166.0"),
             "The SDK runtime can't start codex here: Codex 0.166.0 is older than 0.171.0, the oldest the Agent SDK "
                + "runtime can start. Update Codex. Create the session with --runtime terminal."),
        ]
        for (check, message) in cases {
            let h = try await harness(SDKRuntimeSettings(enabled: true), hostCheck: check)
            let response = await h.create(["runtime": .string("sdk"), "agent_kind": .string("codex")])
            #expect(response.error?.code == RPCErrorCode.applicationError)
            #expect(response.error?.message == message)
            #expect(await h.sessions.isEmpty)
            #expect(h.stored.isEmpty)
        }
        let h = try await harness(SDKRuntimeSettings(enabled: true), hostCheck: Self.hostCheck(runs: nil))
        // Claude Code is unaffected.
        let claude = await h.create(["runtime": .string("sdk"), "agent_kind": .string("claude-code")])
        #expect(claude.result?["agent_runtime"] == .string("sdk"))
    }

    /// crow#2037: `crow new-session --runtime sdk --agent opencode`, the SDK
    /// default, and a host that can't start OpenCode.
    @Test("OpenCode: sdk where this host starts it, else refused with the reason, or a terminal by default")
    func opencodeWorkSession() async throws {
        AgentRegistry.shared.register(OpenCodeAgent())
        let ready = Self.hostCheck(runs: ["claude", "codex", "opencode"], opencodeVersion: "2.6.7")
        let explicit: [String: JSONValue] = ["runtime": .string("sdk"), "agent_kind": .string("opencode")]
        for params in [explicit, ["agent_kind": .string("opencode")]] {
            let h = try await harness(Self.on, hostCheck: ready)
            let made = await h.create(params)
            #expect(made.error == nil, "\(made.error?.message ?? "")")
            let stored = try #require(h.stored.first)
            #expect(stored.agentKind == .openCode && stored.agentRuntime == .sdk)
        }
        let auto = try await harness(Self.on, hostCheck: ready)
        let refusedMode = await auto.create(explicit.merging(["permission_mode": .string("auto")]) { a, _ in a })
        #expect(refusedMode.error?.message.contains("acceptEdits") == true, "\(refusedMode.error?.message ?? "")")
        #expect(auto.stored.isEmpty)

        let cases: [(AgentRuntimeStatusService, String)] = [
            (Self.hostCheck(opencodeVersion: "2.6.7"), "runner can't start opencode (it runs claude, codex)"),
            (Self.hostCheck(runs: ["claude", "opencode"], opencodeVersion: "1.1.29"), "OpenCode 1.1.29 is older than 2.6.7"),
            (Self.hostCheck(runs: ["claude", "opencode"]), "OpenCode (`opencode`) was not found"),
        ]
        for (check, why) in cases {
            let h = try await harness(Self.on, hostCheck: check)
            let refused = await h.create(explicit)
            #expect(refused.error?.message.hasPrefix("The SDK runtime can't start opencode here: ") == true)
            #expect(refused.error?.message.contains(why) == true, "\(refused.error?.message ?? "")")
            #expect(h.stored.isEmpty)
            let kept = await h.create(["agent_kind": .string("opencode")])
            #expect(kept.result?["agent_runtime"] == .string("terminal"), "\(why)")
        }
    }

    /// crow#2042: `crow new-session --runtime sdk --agent grok` on both of
    /// Grok Build's majors, the SDK default, and a host that can't start it.
    @Test("Grok Build: sdk where this host starts it, else refused with the reason, or a terminal by default")
    func grokWorkSession() async throws {
        AgentRegistry.shared.register(GrokAgent())
        let runs = ["claude", "codex", "opencode", "grok"]
        let explicit: [String: JSONValue] = ["runtime": .string("sdk"), "agent_kind": .string("grok")]
        for version in ["1.0.122 (6601fc1d2a9d)", "2.0.31 (6601fc1d2a9d, public 1.0.122) [unified]"] {
            for params in [explicit, ["agent_kind": .string("grok")]] {
                let h = try await harness(Self.on, hostCheck: Self.hostCheck(runs: runs, grokVersion: version))
                let made = await h.create(params)
                #expect(made.error == nil, "\(made.error?.message ?? "")")
                let stored = try #require(h.stored.first)
                #expect(stored.agentKind == .grok && stored.agentRuntime == .sdk)
            }
        }
        let auto = try await harness(Self.on, hostCheck: Self.hostCheck(runs: runs, grokVersion: "2.0.31"))
        let refusedMode = await auto.create(explicit.merging(["permission_mode": .string("auto")]) { a, _ in a })
        #expect(refusedMode.error?.message.contains("Use one of: plan, default.") == true, "\(refusedMode.error?.message ?? "")")
        #expect(auto.stored.isEmpty)

        let cases: [(AgentRuntimeStatusService, String)] = [
            (Self.hostCheck(grokVersion: "2.0.31"), "runner can't start grok (it runs claude, codex)"),
            (Self.hostCheck(runs: runs, grokVersion: "1.0.98 (abc)"), "Grok Build 1.0.98 is older than 1.0.122"),
            (Self.hostCheck(runs: runs, grokVersion: "2.0.7 (abc, public 1.0.122)"), "Grok Build 2.0.7 is older than 2.0.31"),
            (Self.hostCheck(runs: runs), "Grok Build (`grok`) was not found"),
        ]
        for (check, why) in cases {
            let h = try await harness(Self.on, hostCheck: check)
            let refused = await h.create(explicit)
            #expect(refused.error?.message.hasPrefix("The SDK runtime can't start grok here: ") == true)
            #expect(refused.error?.message.contains(why) == true, "\(refused.error?.message ?? "")")
            #expect(h.stored.isEmpty)
            let kept = await h.create(["agent_kind": .string("grok")])
            #expect(kept.result?["agent_runtime"] == .string("terminal"), "\(why)")
        }
    }

    /// crow#2044: `crow new-session --runtime sdk --agent antigravity` on the
    /// two versions the probe passed, the SDK default, and a host that can't
    /// start it.
    @Test("Antigravity: sdk where this host starts it, else refused with the reason, or a terminal by default")
    func antigravityWorkSession() async throws {
        AgentRegistry.shared.register(AntigravityAgent())
        let runs = ["claude", "codex", "opencode", "grok", "antigravity"]
        let explicit: [String: JSONValue] = ["runtime": .string("sdk"), "agent_kind": .string("antigravity")]
        for version in ["1.6.1", "1.6.5"] {
            for params in [explicit, ["agent_kind": .string("antigravity")]] {
                let h = try await harness(Self.on, hostCheck: Self.hostCheck(runs: runs, antigravityVersion: version))
                let made = await h.create(params)
                #expect(made.error == nil, "\(made.error?.message ?? "")")
                let stored = try #require(h.stored.first)
                #expect(stored.agentKind == .antigravity && stored.agentRuntime == .sdk)
            }
        }
        let auto = try await harness(Self.on, hostCheck: Self.hostCheck(runs: runs, antigravityVersion: "1.6.5"))
        let refusedMode = await auto.create(explicit.merging(["permission_mode": .string("auto")]) { a, _ in a })
        #expect(
            refusedMode.error?.message.contains("Use one of: plan, default, acceptEdits.") == true,
            "\(refusedMode.error?.message ?? "")")
        #expect(auto.stored.isEmpty)

        let cases: [(AgentRuntimeStatusService, String)] = [
            (Self.hostCheck(antigravityVersion: "1.6.5"), "runner can't start antigravity (it runs claude, codex)"),
            (Self.hostCheck(runs: runs, antigravityVersion: "1.6.0"), "Antigravity 1.6.0 is older than 1.6.1"),
            (Self.hostCheck(runs: runs), "Antigravity (`agy`) was not found"),
        ]
        for (check, why) in cases {
            let h = try await harness(Self.on, hostCheck: check)
            let refused = await h.create(explicit)
            #expect(refused.error?.message.hasPrefix("The SDK runtime can't start antigravity here: ") == true)
            #expect(refused.error?.message.contains(why) == true, "\(refused.error?.message ?? "")")
            #expect(h.stored.isEmpty)
            let kept = await h.create(["agent_kind": .string("antigravity")])
            #expect(kept.result?["agent_runtime"] == .string("terminal"), "\(why)")
        }
    }

    // MARK: - start-review --runtime (crow#1635)

    /// The `start-review` / `batch-start-review` `runtime` param, checked
    /// before anything is cloned: absent is the review default (resolved at
    /// kickoff), a bad value is a param error, and an explicit `sdk` the review
    /// can't run on is refused with the reason.
    @Test("start-review's runtime param: absent, terminal, sdk, refused and bad values")
    func reviewRuntimeParamIsCheckedFirst() async throws {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        func param(_ value: JSONValue?, _ sdkRuntime: SDKRuntimeSettings?, reviewAgent: AgentKind = .claudeCode)
            async throws -> AgentRuntime?
        {
            let service = await MainActor.run { () -> SessionService in
                let appState = AppState()
                appState.agentsByKind = [SessionKind.review.rawValue: reviewAgent]
                return SessionService(store: JSONStore.temporary(), appState: appState)
            }
            var params: [String: JSONValue] = ["url": .string("https://github.com/acme/widgets/pull/7")]
            if let value { params["runtime"] = value }
            return try await reviewRuntimeParam(params, sessionService: service, devRoot: try devRoot(sdkRuntime))
        }
        let on = SDKRuntimeSettings(enabled: true)
        #expect(try await param(nil, on) == nil)
        #expect(try await param(.null, on) == nil)
        #expect(try await param(.string("terminal"), nil) == .terminal)
        #expect(try await param(.string("sdk"), on) == .sdk)

        /// The refusal's code and message, or nil when it was accepted.
        func refusal(_ value: JSONValue, _ sdkRuntime: SDKRuntimeSettings?, reviewAgent: AgentKind = .claudeCode)
            async -> (code: Int, message: String)?
        {
            do {
                _ = try await param(value, sdkRuntime, reviewAgent: reviewAgent)
                return nil
            } catch let error as DaemonRPCError {
                return (error.rpcErrorCode, error.localizedDescription)
            } catch {
                return (0, "unexpected \(error)")
            }
        }
        let off = await refusal(.string("sdk"), SDKRuntimeSettings(enabled: false))
        #expect(off?.code == RPCErrorCode.applicationError)
        #expect(off?.message == "The SDK runtime is off: crow agents set --sdk-runtime true")
        // A Codex review takes the SDK where the host check says Codex starts
        // (crow#1875), and is refused, naming why, where it hasn't said so.
        let codex = await refusal(.string("sdk"), on, reviewAgent: .codex)
        #expect(codex?.code == RPCErrorCode.applicationError)
        #expect(codex?.message.hasPrefix("The SDK runtime can't start codex here") == true)
        let codexService = await MainActor.run { () -> SessionService in
            let appState = AppState()
            appState.agentsByKind = [SessionKind.review.rawValue: .codex]
            return SessionService(store: JSONStore.temporary(), appState: appState)
        }
        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        let codexHost = AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "codex"]),
            node: ok, claude: ok,
            codex: AgentRuntimeComponentStatus(found: true, version: "0.171.0", ok: true))
        #expect(try await reviewRuntimeParam(
            ["url": .string("https://github.com/acme/widgets/pull/7"), "runtime": .string("sdk")],
            sessionService: codexService, devRoot: try devRoot(on), sdkHost: { codexHost }) == .sdk)
        let cursor = await refusal(.string("sdk"), on, reviewAgent: .cursor)
        #expect(cursor?.message.hasPrefix("The SDK runtime runs Claude Code, Codex, OpenCode, Grok Build and Antigravity only") == true)
        // An OpenCode review (crow#2039) by the same rule as Codex's.
        let opencode = await refusal(.string("sdk"), on, reviewAgent: .openCode)
        #expect(opencode?.message.hasPrefix("The SDK runtime can't start opencode here") == true, "\(opencode?.message ?? "")")
        let opencodeService = await MainActor.run { () -> SessionService in
            let appState = AppState()
            appState.agentsByKind = [SessionKind.review.rawValue: .openCode]
            return SessionService(store: JSONStore.temporary(), appState: appState)
        }
        let opencodeHost = AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "opencode"]),
            node: ok, claude: ok, opencode: AgentRuntimeComponentStatus(found: true, version: "2.6.7", ok: true))
        #expect(try await reviewRuntimeParam(
            ["url": .string("https://github.com/acme/widgets/pull/7"), "runtime": .string("sdk")],
            sessionService: opencodeService, devRoot: try devRoot(on), sdkHost: { opencodeHost }) == .sdk)
        for bad: JSONValue in [.string("tmux"), .string(""), .bool(true)] {
            let refused = await refusal(bad, on)
            #expect(refused?.code == RPCErrorCode.invalidParams, "\(bad)")
            #expect(refused?.message == "runtime must be terminal or sdk")
        }
    }

    @Test("an explicit sdk is refused for a kind other than work; a bad runtime is a param error")
    func refusedKindAndBadValue() async throws {
        let h = try await harness(Self.on)
        let manager = await h.create(["runtime": .string("sdk"), "kind": .string("manager")])
        #expect(manager.error?.code == RPCErrorCode.invalidParams)
        // Managers run on the SDK through create-manager (crow#1634), which the error names.
        #expect(manager.error?.message.contains("crow create-manager --runtime sdk") == true)
        // A review comes from its pull request (crow#1635).
        let review = await h.create(["runtime": .string("sdk"), "kind": .string("review")])
        #expect(review.error?.code == RPCErrorCode.invalidParams)
        #expect(review.error?.message.contains("crow start-review --url <pr-url> --runtime sdk") == true)
        for bad: JSONValue in [.string("tmux"), .string(""), .bool(true)] {
            let response = await h.create(["runtime": bad])
            #expect(response.error?.code == RPCErrorCode.invalidParams)
        }
        #expect(await h.sessions.isEmpty)
    }

    // MARK: - start-agent, against the supervisor and a fake runner

    typealias Supervised = AgentRuntimeSupervisorTests

    /// An SDK session known to both crowd's state (what `start-agent` checks)
    /// and the supervisor's view of the sessions (what it starts).
    @MainActor
    private func sdkSession(
        _ f: Supervised.Fixture, conversation: String? = nil, runtime: AgentRuntime = .sdk, worktree: Bool = true
    ) -> (AppState, Session) {
        let session = f.sessions.add(runtime: runtime, conversation: conversation)
        let appState = AppState()
        appState.sessions = [session]
        if worktree {
            appState.worktrees[session.id] = [SessionWorktree(
                sessionID: session.id, repoName: "crow", repoPath: "/repo", worktreePath: f.sessions.worktree,
                branch: "feature/x", isPrimary: true)]
        }
        return (appState, session)
    }

    /// Each test's own: crowd's one ledger is pruned against each call's
    /// `AppState`, which here holds only that test's session.
    private let launches = AgentLaunchLedger()

    private func call(
        _ appState: AppState, _ runtime: (any AgentRuntimeControl)?, _ params: [String: JSONValue]
    ) async -> JSONRPCResponse {
        let router = CommandRouter(handlers: makeAgentRuntimeHandlers(
            status: nil, appState: appState, agentRuntime: runtime, launches: launches))
        return await router.handle(request: JSONRPCRequest(id: 1, method: "start-agent", params: params))
    }

    private func textBlocks(_ frame: [String: JSONValue]) -> [String] {
        (frame["content"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["type"]?.stringValue == "text" ? $0.objectValue?["text"]?.stringValue : nil
        }
    }

    @Test("start-agent starts the runner in the worktree in plan mode and the prompt reaches it as the first message")
    func startsInPlanModeWithFirstMessage() async throws {
        let f = try Supervised.Fixture()
        defer { f.cleanUp() }
        let (appState, session) = await sdkSession(f)
        let supervisor = f.supervisor()

        let response = await call(appState, supervisor, [
            "session_id": .string(session.id.uuidString), "prompt": .string("Fix the login bug."),
        ])
        #expect(response.error == nil)
        #expect(response.result?["session_id"] == .string(session.id.uuidString))
        #expect(response.result?["agent_runtime"] == .string("sdk"))
        #expect(response.result?["conversation_id"] == .null)

        let runner = try #require(f.world.read { $0.runners.first })
        let options = try #require(runner.frames("start").first?["options"]?.objectValue)
        #expect(options["cwd"]?.stringValue == f.sessions.worktree)
        #expect(options["permission_mode"]?.stringValue == "plan")
        #expect(options["resume"] == nil)
        let message = try #require(runner.frames("message").first)
        #expect(textBlocks(message) == ["Fix the login bug."])
        #expect(message["mode"]?.stringValue == "start")
        #expect(runner.frames("message").count == 1)
    }

    @Test("start-agent starts in auto mode when coderViewAutoPermissionMode is on")
    func startsInAutoMode() async throws {
        let f = try Supervised.Fixture()
        defer { f.cleanUp() }
        f.sessions.update { $0.coderAuto = true }
        let (appState, session) = await sdkSession(f)
        let response = await call(appState, f.supervisor(), [
            "session_id": .string(session.id.uuidString), "prompt": .string("Go."),
        ])
        #expect(response.error == nil)
        let runner = try #require(f.world.read { $0.runners.first })
        #expect(runner.frames("start").first?["options"]?.objectValue?["permission_mode"]?.stringValue == "auto")
        #expect(f.sessions.read { $0.modes[session.id] } == "auto")
    }

    @Test("a session with a conversation resumes it by id, and the result names it")
    func resumesByID() async throws {
        let f = try Supervised.Fixture()
        defer { f.cleanUp() }
        let (appState, session) = await sdkSession(f, conversation: "conv-1622")
        let response = await call(appState, f.supervisor(), [
            "session_id": .string(session.id.uuidString), "prompt": .string("Carry on."),
        ])
        #expect(response.result?["conversation_id"] == .string("conv-1622"))
        let runners = f.world.read { $0.runners }
        #expect(runners.count == 1)
        let options = try #require(runners.first?.frames("start").first?["options"]?.objectValue)
        #expect(options["resume"]?.stringValue == "conv-1622")
        #expect(options["continue"] == nil)
    }

    @Test("with no prompt, the runner starts and no message is sent")
    func noPrompt() async throws {
        let f = try Supervised.Fixture()
        defer { f.cleanUp() }
        let (appState, session) = await sdkSession(f)
        let response = await call(appState, f.supervisor(), ["session_id": .string(session.id.uuidString)])
        #expect(response.error == nil)
        let runner = try #require(f.world.read { $0.runners.first })
        #expect(runner.frames("start").count == 1)
        #expect(runner.frames("message").isEmpty)
    }

    @Test("a session whose runner is already running is refused, and no second runner starts")
    func refusesRunning() async throws {
        let f = try Supervised.Fixture()
        defer { f.cleanUp() }
        let (appState, session) = await sdkSession(f)
        let supervisor = f.supervisor()
        let params: [String: JSONValue] = ["session_id": .string(session.id.uuidString), "prompt": .string("One.")]
        #expect(await call(appState, supervisor, params).error == nil)
        let again = await call(appState, supervisor, params)
        #expect(again.error?.message.contains("already running") == true)
        #expect(f.world.read { $0.runners.count } == 1)
        #expect(f.world.read { $0.runners.first?.frames("message").count } == 1)
    }

    @Test("a terminal session and a session with no worktree are refused before the runner is touched")
    func refusesTerminalAndNoWorktree() async throws {
        let f = try Supervised.Fixture()
        defer { f.cleanUp() }
        let supervisor = f.supervisor()
        let (terminalState, terminal) = await sdkSession(f, runtime: .terminal)
        let refused = await call(terminalState, supervisor, ["session_id": .string(terminal.id.uuidString)])
        #expect(refused.error?.code == RPCErrorCode.applicationError)
        #expect(refused.error?.message.contains("terminal runtime") == true)

        let (bareState, bare) = await sdkSession(f, worktree: false)
        let noWorktree = await call(bareState, supervisor, ["session_id": .string(bare.id.uuidString)])
        #expect(noWorktree.error?.message.contains("no worktree") == true)
        #expect(f.world.read { $0.launches.isEmpty })
    }

    @Test("the supervisor's own refusal comes back as the error")
    func supervisorRefusal() async throws {
        let f = try Supervised.Fixture()
        defer { f.cleanUp() }
        f.sessions.update { $0.flag = false }
        let (appState, session) = await sdkSession(f)
        let response = await call(appState, f.supervisor(), [
            "session_id": .string(session.id.uuidString), "prompt": .string("Go."),
        ])
        #expect(response.error?.code == RPCErrorCode.applicationError)
        #expect(response.error?.message.contains("The SDK runtime is off") == true)
        #expect(f.world.read { $0.launches.isEmpty })
    }

    @Test("bad params: no session id, an unknown session, a non-string prompt, no supervisor")
    func badParams() async throws {
        let f = try Supervised.Fixture()
        defer { f.cleanUp() }
        let (appState, session) = await sdkSession(f)
        let supervisor = f.supervisor()
        #expect(await call(appState, supervisor, [:]).error?.code == RPCErrorCode.invalidParams)
        #expect(await call(appState, supervisor, ["session_id": .string("nope")]).error?.code == RPCErrorCode.invalidParams)
        #expect(await call(appState, supervisor, ["session_id": .string(UUID().uuidString)]).error?.code
            == RPCErrorCode.invalidParams)
        #expect(await call(appState, supervisor, [
            "session_id": .string(session.id.uuidString), "prompt": .int(3),
        ]).error?.code == RPCErrorCode.invalidParams)
        #expect(await call(appState, nil, ["session_id": .string(session.id.uuidString)]).error?.code
            == RPCErrorCode.applicationError)
        #expect(f.world.read { $0.launches.isEmpty })
    }

    // MARK: - start-agent's deadline

    /// A runtime whose start or send waits until the test releases it, so
    /// "the call returned before the operation finished" needs no wall clock.
    final class StallingRuntime: AgentRuntimeControl, @unchecked Sendable {
        private let lock = NSLock()
        private var stallStart = false
        private var stallSend = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var released = false
        private var state: AgentRunnerState = .stopped
        private(set) var sent: [[AgentRuntimeContentBlock]] = []
        private(set) var sentIDs: [UUID] = []
        private var sentAttachments: [[AgentRuntimeAttachment]] = []
        private(set) var finished = 0
        private var sendErrors: [AgentRuntimeError] = []

        func stall(start: Bool, send: Bool) { lock.withLock { stallStart = start; stallSend = send } }
        /// The next sends fail with these, in order.
        func failSends(_ errors: AgentRuntimeError...) { lock.withLock { sendErrors = errors } }
        var finishedCount: Int { lock.withLock { finished } }
        var sentContent: [[AgentRuntimeContentBlock]] { lock.withLock { sent } }
        var commandIDs: [UUID] { lock.withLock { sentIDs } }
        var attachments: [[AgentRuntimeAttachment]] { lock.withLock { sentAttachments } }

        /// Let every stalled call finish.
        func release() {
            let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                released = true
                defer { waiting = [] }
                return waiting
            }
            for continuation in all { continuation.resume() }
        }

        private func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now = lock.withLock { () -> Bool in
                    if released { return true }
                    waiting.append(continuation)
                    return false
                }
                if now { continuation.resume() }
            }
            lock.withLock { finished += 1 }
        }

        func start(session: UUID) async throws -> AgentRunnerInfo {
            // Up from the moment it was asked for, as the supervisor's slot is.
            lock.withLock { state = .running }
            if lock.withLock({ stallStart }) { await wait() }
            return AgentRunnerInfo(state: .running, runnerID: "runner-stub", connected: true)
        }

        func send(
            session: UUID, content: [AgentRuntimeContentBlock], attachments: [AgentRuntimeAttachment], commandID: UUID,
            mode: AgentRuntimeSendMode
        ) async throws {
            let failure = lock.withLock { () -> AgentRuntimeError? in
                sent.append(content)
                sentIDs.append(commandID)
                sentAttachments.append(attachments)
                return sendErrors.isEmpty ? nil : sendErrors.removeFirst()
            }
            if let failure { throw failure }
            if lock.withLock({ stallSend }) { await wait() }
        }

        func respond(session: UUID, requestID: String, response: AgentRuntimeResponse, commandID: String) async throws {}
        func interrupt(session: UUID, commandID: String) async throws {}
        func forceStop(session: UUID, commandID: String) async throws {}
        func setOptions(session: UUID, options: AgentRuntimeOptionsChange, commandID: String) async throws
            -> AgentOptionsReceipt { AgentOptionsReceipt(applied: .now) }
        func catalog(session: UUID) async throws -> AgentRuntimeCatalog { throw AgentRuntimeError.notRunning }
        func cachedCatalog(session: UUID) -> AgentRuntimeCatalog? { nil }
        func stop(session: UUID, reason: String) async throws {}
        func status(session: UUID) async -> AgentRunnerInfo { AgentRunnerInfo(state: lock.withLock { state }) }
        func runnerInfo(session: UUID) -> AgentRunnerInfo { AgentRunnerInfo(state: lock.withLock { state }) }
    }

    @MainActor
    private func plainSDKSession() -> (AppState, UUID) {
        let session = Session(name: "deadline", agentRuntime: .sdk)
        let appState = AppState()
        appState.sessions = [session]
        appState.worktrees[session.id] = [SessionWorktree(
            sessionID: session.id, repoName: "crow", repoPath: "/repo", worktreePath: "/repo-wt",
            branch: "b", isPrimary: true)]
        return (appState, session.id)
    }

    @Test("past the deadline, the error names the step that didn't finish: the runner, or the first message")
    func deadlineNamesTheStep() async throws {
        let (appState, id) = await plainSDKSession()
        let runtime = StallingRuntime()
        defer { runtime.release() }

        runtime.stall(start: true, send: false)
        await #expect {
            _ = try await AgentRuntimeLaunch.start(
                sessionID: id, prompt: "secret prompt", appState: appState, runtime: runtime, limit: .milliseconds(200),
                ledger: launches)
        } throws: { error in
            let message = (error as? DaemonRPCError)?.localizedDescription ?? ""
            return message.contains(AgentRuntimeLaunch.Step.runnerReady.rawValue)
                && message.contains("200 ms") && !message.contains("secret prompt")
        }
        // The call returned at the deadline while start was still waiting.
        #expect(runtime.finishedCount == 0)
        #expect(runtime.sentContent.isEmpty)
        runtime.release()

        let second = StallingRuntime()
        defer { second.release() }
        second.stall(start: false, send: true)
        await #expect {
            _ = try await AgentRuntimeLaunch.start(
                sessionID: id, prompt: "secret prompt", appState: appState, runtime: second, limit: .milliseconds(200),
                ledger: launches)
        } throws: { error in
            let message = (error as? DaemonRPCError)?.localizedDescription ?? ""
            return message.contains(AgentRuntimeLaunch.Step.firstMessage.rawValue) && !message.contains("secret prompt")
        }
        #expect(second.finishedCount == 0)
        #expect(second.sentContent == [[.text("secret prompt")]])
    }

    @Test("files attached in New go with the first message")
    func attachmentsGoWithTheFirstMessage() async throws {
        let (appState, id) = await plainSDKSession()
        let runtime = StallingRuntime()
        defer { runtime.release() }
        let files = [AgentRuntimeAttachment(path: "/t/shot.png", name: "shot.png")]
        _ = try await AgentRuntimeLaunch.start(
            sessionID: id, prompt: "Fix this", attachments: files, appState: appState, runtime: runtime,
            ledger: launches)
        #expect(runtime.sentContent == [[.text("Fix this")]])
        #expect(runtime.attachments == [files])
    }

    // MARK: - A launch that fails between its steps

    @Test("the runner refused the first message: a retry reaches the same runner under a new id, then the session is launched")
    func retryAfterRefusedFirstMessage() async throws {
        let f = try Supervised.Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.failing["message"] = "the runner is busy" }
        let (appState, session) = await sdkSession(f)
        let supervisor = f.supervisor()
        let params: [String: JSONValue] = [
            "session_id": .string(session.id.uuidString), "prompt": .string("Fix the login bug."),
        ]

        let failed = await call(appState, supervisor, params)
        #expect(failed.error?.message.contains("the runner is busy") == true)
        let runner = try #require(f.world.read { $0.runners.first })
        #expect(await supervisor.status(session: session.id).state == .running, "the runner stays up")

        // The documented retry finishes the launch instead of being refused.
        runner.snapshot { $0.failing = [:] }
        let retried = await call(appState, supervisor, params)
        #expect(retried.error == nil)
        #expect(retried.result?["agent_runtime"] == .string("sdk"))
        #expect(f.world.read { $0.runners.count } == 1, "no second runner")
        let messages = runner.frames("message")
        #expect(messages.map(textBlocks) == [["Fix the login bug."], ["Fix the login bug."]])
        // The runner answers a repeated id with its first answer: here, the refusal.
        #expect(Set(messages.compactMap { $0["command_id"]?.stringValue }).count == 2)

        // Launched now: another start-agent is refused and sends nothing.
        let again = await call(appState, supervisor, params)
        #expect(again.error?.message.contains("already running") == true)
        #expect(runner.frames("message").count == 2)
    }

    @Test("an unknown outcome (crowd's deadline, or no answer in time) is resent under the same id; a refusal under a new one")
    func retryKeepsTheIdOnlyWhenTheMessageMayHaveLanded() async throws {
        let cases: [(name: String, prepare: (StallingRuntime) -> Void, sameID: Bool)] = [
            ("crowd's deadline", { $0.stall(start: false, send: true) }, true),
            ("no answer in time", { $0.failSends(.unavailable("The SDK runtime didn't answer in 30 s.")) }, true),
            ("the runner refused it", { $0.failSends(.runnerFailed("busy")) }, false),
            ("not running", { $0.failSends(.notRunning) }, false),
        ]
        for c in cases {
            let (appState, id) = await plainSDKSession()
            let runtime = StallingRuntime()
            defer { runtime.release() }
            let ledger = AgentLaunchLedger()

            c.prepare(runtime)
            await #expect(throws: DaemonRPCError.self, "\(c.name)") {
                _ = try await AgentRuntimeLaunch.start(
                    sessionID: id, prompt: "Go.", appState: appState, runtime: runtime, limit: .milliseconds(200),
                    ledger: ledger)
            }
            #expect(await ledger.unfinished(id) != nil, "\(c.name): the launch is unfinished")

            // The runner is up without its first message: the retry finishes it.
            runtime.stall(start: false, send: false)
            _ = try await AgentRuntimeLaunch.start(
                sessionID: id, prompt: "Go.", appState: appState, runtime: runtime, ledger: ledger)
            let ids = runtime.commandIDs
            #expect(ids.count == 2, "\(c.name)")
            #expect((ids.first == ids.last) == c.sameID, "\(c.name)")
            #expect(await ledger.unfinished(id) == nil, "\(c.name): launched")
            await #expect(throws: DaemonRPCError.self, "\(c.name): a third call is refused") {
                _ = try await AgentRuntimeLaunch.start(
                    sessionID: id, prompt: "Go.", appState: appState, runtime: runtime, ledger: ledger)
            }
            #expect(runtime.commandIDs.count == 2, "\(c.name)")
        }
    }

    @Test("a first message the deadline cut short that lands later finishes the launch: a retry is then refused")
    func lateFirstMessageFinishesTheLaunch() async throws {
        let (appState, id) = await plainSDKSession()
        let runtime = StallingRuntime()
        defer { runtime.release() }
        let ledger = AgentLaunchLedger()

        runtime.stall(start: false, send: true)
        await #expect(throws: DaemonRPCError.self) {
            _ = try await AgentRuntimeLaunch.start(
                sessionID: id, prompt: "Go.", appState: appState, runtime: runtime, limit: .milliseconds(200),
                ledger: ledger)
        }
        runtime.release()
        #expect(await Self.eventually { await ledger.unfinished(id) == nil })
        await #expect(throws: DaemonRPCError.self) {
            _ = try await AgentRuntimeLaunch.start(
                sessionID: id, prompt: "Go.", appState: appState, runtime: runtime, ledger: ledger)
        }
        #expect(runtime.commandIDs.count == 1)
    }

    /// Start-agent in the background until `runner` (the session's first)
    /// holds its first message, then crash that runner before it answers.
    private func launchThenCrashBeforeTheAnswer(
        _ f: Supervised.Fixture, _ appState: AppState, _ supervisor: AgentRuntimeSupervisor, _ session: Session,
        _ params: [String: JSONValue]
    ) async throws -> JSONRPCResponse {
        f.world.configure = { $0.silent = ["message"] }
        let launch = Task { await call(appState, supervisor, params) }
        #expect(await Self.eventually { f.world.read { $0.runners.first }?.frames("message").count == 1 })
        let first = try #require(f.world.read { $0.runners.first })
        f.world.configure = { _ in }
        first.crash()
        let failed = await launch.value
        #expect(await Self.eventually { await supervisor.status(session: session.id).state == .stopped })
        return failed
    }

    @Test("a first message whose runner died unanswered is not resent into the conversation a new runner resumes")
    func replacedRunnerResumingTheConversationGetsNoResend() async throws {
        let f = try Supervised.Fixture()
        defer { f.cleanUp() }
        let (appState, session) = await sdkSession(f, conversation: "conv-1")
        let supervisor = f.supervisor()
        let params: [String: JSONValue] = [
            "session_id": .string(session.id.uuidString), "prompt": .string("Fix the login bug."),
        ]

        let failed = try await launchThenCrashBeforeTheAnswer(f, appState, supervisor, session, params)
        #expect(failed.error?.message.contains("exited") == true, "the outcome is unknown")

        // The retry starts a new runner, which resumes conv-1: the message may
        // be in it, and this runner would apply its id again. Nothing is sent.
        let retried = await call(appState, supervisor, params)
        let message = retried.error?.message ?? ""
        #expect(message.contains("wasn't sent again"))
        #expect(message.contains("agent_conversations"))
        #expect(!message.contains("Fix the login bug."))
        let runners = f.world.read { $0.runners }
        #expect(runners.count == 2)
        let second = try #require(runners.last)
        #expect(second.runnerID != runners.first?.runnerID)
        #expect(second.frames("start").first?["options"]?.objectValue?["resume"]?.stringValue == "conv-1")
        #expect(second.frames("message").isEmpty)

        // That ends the launch: the running agent is refused as usual.
        let again = await call(appState, supervisor, params)
        #expect(again.error?.message.contains("already running") == true)
        #expect(second.frames("message").isEmpty)
    }

    @Test("with no conversation to resume, a first message whose runner died unanswered goes to the new runner")
    func replacedRunnerWithANewConversationGetsTheMessage() async throws {
        let f = try Supervised.Fixture()
        defer { f.cleanUp() }
        let (appState, session) = await sdkSession(f)
        let supervisor = f.supervisor()
        let params: [String: JSONValue] = [
            "session_id": .string(session.id.uuidString), "prompt": .string("Fix the login bug."),
        ]

        let failed = try await launchThenCrashBeforeTheAnswer(f, appState, supervisor, session, params)
        #expect(failed.error != nil)

        // A new conversation can't hold the lost message: the retry sends it.
        let retried = await call(appState, supervisor, params)
        #expect(retried.error == nil)
        let runners = f.world.read { $0.runners }
        #expect(runners.count == 2)
        let second = try #require(runners.last)
        #expect(second.frames("start").first?["options"]?.objectValue?["resume"] == nil)
        #expect(second.frames("message").map(textBlocks) == [["Fix the login bug."]])
    }

    @Test("the ledger drops the launches of deleted sessions")
    func ledgerForgetsDeletedSessions() async {
        let ledger = AgentLaunchLedger()
        let kept = UUID(), deleted = UUID()
        _ = await ledger.begin(kept)
        _ = await ledger.begin(deleted)
        await ledger.forget(except: [kept])
        #expect(await ledger.unfinished(kept) != nil)
        #expect(await ledger.unfinished(deleted) == nil)
    }

    @Test("a message with an unknown outcome went to another runner unless that runner gave the same id")
    func wentToAnotherRunner() {
        var launch = AgentLaunchLedger.Launch(messageID: UUID())
        #expect(!launch.wentToAnotherRunner(than: "r2"), "not sent yet")
        launch.sent = true
        launch.runnerID = "r1"
        #expect(!launch.wentToAnotherRunner(than: "r1"))
        #expect(launch.wentToAnotherRunner(than: "r2"))
        #expect(launch.wentToAnotherRunner(than: nil))
        launch.runnerID = nil
        #expect(launch.wentToAnotherRunner(than: nil), "no id proves nothing")
    }

    @Test("only a timeout or a dropped connection may have reached the runner")
    func mayHaveLanded() {
        #expect(AgentRuntimeLaunch.mayHaveLanded(AgentRuntimeError.unavailable("timed out")))
        #expect(!AgentRuntimeLaunch.mayHaveLanded(AgentRuntimeError.runnerFailed("busy")))
        #expect(!AgentRuntimeLaunch.mayHaveLanded(AgentRuntimeError.refused("no")))
        #expect(!AgentRuntimeLaunch.mayHaveLanded(AgentRuntimeError.notRunning))
    }

    static func eventually(_ timeout: Duration = .seconds(10), _ check: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await check() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await check()
    }

    @Test("the deadline covers the whole call, and is 60 s")
    func deadlineIsSixtySeconds() {
        #expect(AgentRuntimeLaunch.limit == .seconds(60))
        #expect(AgentRuntimeLaunch.describe(.seconds(60)) == "60 s")
        #expect(AgentRuntimeLaunch.describe(.milliseconds(250)) == "250 ms")
    }
}
