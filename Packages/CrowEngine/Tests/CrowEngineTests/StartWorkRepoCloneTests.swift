import CrowAntigravity
import CrowClaude
import CrowCodex
import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// `start-work` on a GitHub repo with no clone by that name: a clone with the
/// repo's old name is used, else the repo is cloned where one workspace
/// claims it.
@Suite("Start work: missing clones and renamed repos")
struct StartWorkRepoCloneTests {
    static let url = "https://github.com/acme/api/issues/45"
    static let ok = StartWorkRunnerTests.ok
    static let claims = WorkspaceInfo(name: "Acme", alwaysInclude: ["acme/*"])
    static let other = WorkspaceInfo(name: "Other")

    /// The workspace folders, GitHub's names, and what was asked of each.
    final class World: @unchecked Sendable {
        private let lock = NSLock()
        let fake = FakeStartWorkIO()
        private var _names: Result<[String: String], StartWorkIOError> = .success(["acme/api": "acme/api"])
        private var _cloneFails: StartWorkIOError?
        private var _lookups: [[String]] = []
        private var _cloned: [String] = []
        /// Runs inside each clone, before it lands.
        var duringClone: @Sendable () async -> Void = {}

        init(_ clones: [String: [StartWorkClone]] = [:]) {
            fake.clones = clones
            fake.setupResults = [StartWorkRepoCloneTests.ok, StartWorkRepoCloneTests.ok]
        }

        private func with<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
        var names: Result<[String: String], StartWorkIOError> {
            get { with { _names } } set { with { _names = newValue } }
        }
        var cloneFails: StartWorkIOError? { get { with { _cloneFails } } set { with { _cloneFails = newValue } } }
        var lookups: [[String]] { with { _lookups } }
        var cloned: [String] { with { _cloned } }

        var io: StartWorkIO {
            var io = fake.io
            io.currentNames = { slugs in self.with { self._lookups.append(slugs); return self._names } }
            io.cloneRepo = { slug, dir, name in
                self.with { self._cloned.append("\(slug) \(dir)/\(name)") }
                await self.duringClone()
                if let error = self.cloneFails { return .failure(error) }
                self.fake.with {
                    self.fake.clones[dir, default: []].append(StartWorkClone(
                        name: name, path: "\(dir)/\(name)",
                        remote: StartWorkRemote(host: "github.com", slug: slug.lowercased())))
                }
                return .success(())
            }
            return io
        }

        func runner(_ workspaces: [WorkspaceInfo], locks: StartWorkRepoLocks = StartWorkRepoLocks()) -> StartWorkRunner {
            var config = AppConfig()
            config.workspaces = workspaces
            return StartWorkRunner(
                devRoot: "/dev", config: config, io: io, claims: StartWorkClaims(), repoLocks: locks)
        }
    }

    static func clone(_ path: String, _ remote: String?, _ found: StartWorkClone.Found = .inFolder) -> StartWorkClone {
        StartWorkClone(
            name: (path as NSString).lastPathComponent, path: path, remote: remote.flatMap(StartWorkRemote.parse),
            found: found)
    }

    static func partialWorkspace(_ result: [String: JSONValue]) -> String? {
        result["partial"]?.objectValue?["workspace"]?.stringValue
    }

    // MARK: Cloning

    @Test func aClaimedRepoWithNoCloneIsClonedAndSetUp() async {
        let world = World()
        let result = await world.runner([Self.claims, Self.other]).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("ok"))
        #expect(result["cloned_path"] == .string("/dev/Acme/api"))
        #expect(world.cloned == ["acme/api /dev/Acme/api"])
        #expect(StartWorkRunnerTests.value(world.fake.call(0), "--repo-path") == "/dev/Acme/api")
        #expect(StartWorkRunnerTests.value(world.fake.call(0), "--workspace") == "Acme")
    }

    /// crow#1988: a session here runs in a terminal, which takes none of these.
    /// Refused with no lookup, clone or `setup.sh`, so the next try isn't
    /// stopped by a worktree this one left.
    @Test(arguments: [
        AgentStartChoice(model: "opus"), AgentStartChoice(effort: "high"), AgentStartChoice(permissionMode: "auto"),
    ])
    func anOptionTheSessionCantTakeIsRefusedBeforeAnythingIsMade(_ choice: AgentStartChoice) async {
        let world = World()
        let result = await world.runner([Self.claims]).run(StartWorkRequest(url: Self.url, choice: choice))
        #expect(result["step"] == .string("agent_options"))
        #expect(result["message"]?.stringValue?.contains("SDK runtime") == true)
        #expect(result["cloned_path"] == nil)
        #expect(world.lookups.isEmpty && world.cloned.isEmpty)
        #expect(world.fake.with { world.fake.setupCalls.isEmpty && world.fake.fetchedHosts.isEmpty })
    }

    /// An agent no one has, one that isn't installed, and one `setup.sh`
    /// doesn't launch are refused the same way, never swapped for the
    /// configured one. An installed one goes on to `setup.sh`.
    @Test(arguments: [("cluade-code", "Use one of: antigravity, claude-code."), ("codex", "isn't installed"), ("antigravity", "only on the SDK runtime")])
    func anAgentThisCantStartIsRefusedBeforeAnythingIsMade(kind: String, says: String) async {
        let world = World()
        let registry = AgentRegistry()
        registry.registerKnown(ClaudeCodeAgent(), available: true)
        registry.registerKnown(OpenAICodexAgent(), available: false)
        registry.registerKnown(AntigravityAgent(), available: true)
        var config = AppConfig()
        config.workspaces = [Self.claims]
        let runner = StartWorkRunner(
            devRoot: "/dev", config: config, io: world.io, claims: StartWorkClaims(), agents: registry)
        let result = await runner.run(
            StartWorkRequest(url: Self.url, choice: AgentStartChoice(agent: AgentKind(rawValue: kind))))
        #expect(result["step"] == .string("agent_options"))
        #expect(result["message"]?.stringValue?.contains(says) == true)
        #expect(world.lookups.isEmpty && world.cloned.isEmpty)
        #expect(world.fake.with { world.fake.setupCalls.isEmpty && world.fake.fetchedHosts.isEmpty })

        let right = await runner.run(StartWorkRequest(url: Self.url, choice: AgentStartChoice(agent: .claudeCode)))
        #expect(right["status"] == .string("ok"))
        #expect(StartWorkRunnerTests.value(world.fake.call(0), "--agent-kind") == "claude-code")
    }

    /// The runner's list of agents is the script's.
    @Test func theAgentsAreTheOnesSetupTakes() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let script = try String(
            contentsOf: root.appendingPathComponent("skills/crow-workspace/setup.sh"), encoding: .utf8)
        let kinds = StartWorkRunner.agentKinds.map(\.rawValue).joined(separator: "|")
        #expect(script.contains("      \(kinds)) ;;\n"))
    }

    /// On the SDK runtime a wrong effort is refused the same way, and one the
    /// agent has goes on to `setup.sh`.
    @Test func onTheSDKRuntimeOnlyAWrongOptionIsRefused() async {
        let world = World()
        var config = AppConfig()
        config.workspaces = [Self.claims]
        config.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: [SessionKind.work.rawValue: .sdk])
        let runner = StartWorkRunner(devRoot: "/dev", config: config, io: world.io, claims: StartWorkClaims())
        let wrong = await runner.run(StartWorkRequest(url: Self.url, choice: AgentStartChoice(effort: "hihg")))
        #expect(wrong["step"] == .string("agent_options"))
        #expect(world.cloned.isEmpty)
        // `--runtime terminal` wins over the default, so it takes none.
        let terminal = await runner.run(
            StartWorkRequest(url: Self.url, runtime: "terminal", choice: AgentStartChoice(effort: "high")))
        #expect(terminal["step"] == .string("agent_options"))
        let right = await runner.run(StartWorkRequest(url: Self.url, choice: AgentStartChoice(effort: "high")))
        #expect(right["status"] == .string("ok"))
        #expect(StartWorkRunnerTests.value(world.fake.call(0), "--effort") == "high")
    }

    /// crow#2044: `setup.sh` starts Antigravity on the SDK runtime only, and
    /// no gateway takes it. Each is refused with nothing made, and the same
    /// ticket starts once neither holds.
    @Test func antigravityStartsOnTheSDKRuntimeAndPastNoGateway() async {
        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        let ready = AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "antigravity"]),
            node: ok, claude: ok, antigravity: ok)
        let world = World()
        let registry = AgentRegistry()
        registry.registerKnown(ClaudeCodeAgent(), available: true)
        registry.registerKnown(AntigravityAgent(), available: true)
        func start(
            sdk: Bool = true, host: AgentRuntimeStatus?, gateway: WorkspaceGateway? = nil, runtime: String? = nil,
            configured: Bool = false
        ) async -> [String: JSONValue] {
            var workspace = Self.claims
            workspace.gateway = gateway
            var config = AppConfig()
            config.workspaces = [workspace]
            config.sdkRuntime = SDKRuntimeSettings(enabled: sdk, byKind: [SessionKind.work.rawValue: .sdk])
            if configured { config.agentsByKind[SessionKind.work.rawValue] = .antigravity }
            let runner = StartWorkRunner(
                devRoot: "/dev", config: config, io: world.io, claims: StartWorkClaims(), sdkHost: { host },
                agents: registry)
            let choice = configured ? AgentStartChoice() : AgentStartChoice(agent: .antigravity)
            return await runner.run(StartWorkRequest(url: Self.url, runtime: runtime, choice: choice))
        }
        let gateway = WorkspaceGateway(
            baseURL: "https://gw.example", customHeaders: ["x-citadel-api-key": "sk-citadel-TESTTESTTEST"])
        // Chosen in New, or the workspace's agent for work sessions.
        for configured in [false, true] {
            let terminalOnly = "only on the SDK runtime"
            for (result, says) in [
                (await start(sdk: false, host: ready, configured: configured), terminalOnly),
                (await start(host: nil, configured: configured), terminalOnly),
                (await start(host: ready, runtime: "terminal", configured: configured), terminalOnly),
                (await start(host: nil, runtime: "sdk", configured: configured), "can't start antigravity here"),
                (await start(host: ready, gateway: gateway, configured: configured), "through a gateway"),
            ] {
                #expect(result["step"] == .string("agent_options"), "\(result)")
                #expect(result["message"]?.stringValue?.contains(says) == true, "\(result)")
                #expect(result["message"]?.stringValue?.contains("TESTTEST") == false)
            }
        }
        #expect(world.fake.with { world.fake.setupCalls.isEmpty })
        // The repo has no clone here, and a refusal makes none.
        #expect(world.cloned.isEmpty)

        let started = await start(host: ready)
        #expect(started["status"] == .string("ok"))
        #expect(world.cloned.count == 1)
        #expect(StartWorkRunnerTests.value(world.fake.call(0), "--agent-kind") == "antigravity")
    }

    @Test func aClonedRepoAsksGitHubNothing() async {
        let world = World(["/dev/Acme": [Self.clone("/dev/Acme/api", "git@github.com:acme/api.git")]])
        let result = await world.runner([Self.claims]).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("ok"))
        #expect(result["cloned_path"] == nil)
        #expect(world.lookups.isEmpty && world.cloned.isEmpty)
    }

    /// None, two (an exact name beside a glob too), or a GitLab workspace.
    @Test func noCloneUnlessExactlyOneGitHubWorkspaceClaimsTheRepo() async {
        let exact = WorkspaceInfo(name: "Exact", alwaysInclude: ["acme/api"])
        let lab = WorkspaceInfo(name: "Lab", provider: "gitlab", cli: "glab", alwaysInclude: ["acme/*"])
        for workspaces in [[Self.other], [Self.claims, exact], [lab]] {
            let world = World()
            let result = await world.runner(workspaces).run(StartWorkRequest(url: Self.url))
            #expect(result["step"] == .string("resolve_workspace"))
            #expect(result["message"]?.stringValue?.hasPrefix("No clone of acme/api in any workspace folder under /dev") == true)
            #expect(world.cloned.isEmpty)
        }
    }

    @Test func gitLabAndJiraTicketsNeverLookUpOrClone() async {
        let lab = WorkspaceInfo(
            name: "Lab", provider: "gitlab", cli: "glab", host: "gitlab.example.com", alwaysInclude: ["acme/*"])
        var jira = WorkspaceInfo(name: "Jira", alwaysInclude: ["acme/api"])
        jira.taskProvider = "jira"
        jira.jiraProjectKey = "MAXX"
        jira.jiraSite = "acme.atlassian.net"
        for (workspace, url) in [(lab, "https://gitlab.example.com/acme/api/-/issues/45"), (jira, "MAXX-45")] {
            let world = World()
            let result = await world.runner([workspace]).run(StartWorkRequest(url: url))
            #expect(result["step"] == .string("resolve_workspace"))
            #expect(world.lookups.isEmpty && world.cloned.isEmpty)
        }
    }

    @Test func aFailedCloneIsAStructuredError() async {
        let world = World()
        world.cloneFails = StartWorkIOError("gh repo clone exited 128: fatal: early EOF")
        let result = await world.runner([Self.claims]).run(StartWorkRequest(url: Self.url))
        #expect(result["step"] == .string("clone_repo"))
        #expect(result["message"] == .string(
            "Could not clone acme/api into /dev/Acme/api: gh repo clone exited 128: fatal: early EOF"))
        #expect(Self.partialWorkspace(result) == "Acme")
        #expect(result["cloned_path"] == nil)
        // A later start tries again.
        world.cloneFails = nil
        let again = await world.runner([Self.claims]).run(StartWorkRequest(url: Self.url))
        #expect(again["status"] == .string("ok"))
    }

    /// The clone stays, so a later failure still reports it.
    @Test func aFailureAfterTheCloneStillNamesIt() async {
        let read = World()
        read.fake.issue = .failure(StartWorkIOError("HTTP 404"))
        let setup = World()
        setup.fake.setupResults = [#"{"status":"error","step":"git_worktree_add","message":"no","partial":{}}"#]
        for (world, step) in [(read, "fetch_ticket"), (setup, "git_worktree_add")] {
            let result = await world.runner([Self.claims]).run(StartWorkRequest(url: Self.url))
            #expect(result["step"] == .string(step))
            #expect(result["cloned_path"] == .string("/dev/Acme/api"))
            #expect(Self.partialWorkspace(result) == "Acme")
        }
    }

    /// A start pinned to one workspace doesn't clone into, or name, another.
    @Test func aPinnedStartClonesOnlyInItsOwnWorkspace() async {
        let world = World()
        let refused = await world.runner([Self.claims, Self.other]).run(StartWorkRequest(url: Self.url, workspace: "Other"))
        #expect(refused["step"] == .string("workspace_pin"))
        #expect(refused["partial"] == .object([:]))
        #expect(world.cloned.isEmpty)
        world.names = .failure(StartWorkIOError("offline"))
        let failed = await world.runner([Self.claims, Self.other]).run(StartWorkRequest(url: Self.url, workspace: "Other"))
        #expect(failed["partial"] == .object([:]))
        world.names = .success(["acme/api": "acme/api"])
        let ok = await world.runner([Self.claims, Self.other]).run(StartWorkRequest(url: Self.url, workspace: "acme"))
        #expect(ok["status"] == .string("ok"))
    }

    @Test func aRepoGitHubDoesntShowOrHasRenamedOrDotNamedIsNotCloned() async {
        let world = World()
        world.names = .success([:])
        let hidden = await world.runner([Self.claims]).run(StartWorkRequest(url: Self.url))
        #expect(hidden["message"]?.stringValue?.contains("no such repository") == true)
        world.names = .success(["acme/api": "acme/platform"])
        let old = await world.runner([Self.claims]).run(StartWorkRequest(url: Self.url))
        #expect(old["message"]?.stringValue?.contains("is now acme/platform") == true)
        world.names = .success(["acme/.github": "acme/.github"])
        let dot = await world.runner([Self.claims]).run(StartWorkRequest(url: "https://github.com/acme/.github/issues/1"))
        #expect(dot["step"] == .string("resolve_workspace"))
        #expect(world.cloned.isEmpty)
    }

    // MARK: Renames

    @Test func aCloneWithTheReposOldNameIsUsed() async {
        let world = World(["/dev/Acme": [
            Self.clone("/dev/Acme/old-api", "git@github.com:legacy/Old-API.git"),
            Self.clone("/dev/Acme/web", "https://github.com/acme/web.git"),
            Self.clone("/dev/Acme/elsewhere", "git@gitlab.com:legacy/old-api.git"),
        ]])
        world.names = .success(["acme/api": "acme/api", "legacy/old-api": "acme/api", "acme/web": "acme/web"])
        let result = await world.runner([Self.claims]).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("ok"))
        #expect(result["cloned_path"] == nil)
        // One lookup, and nothing about a repo on another host.
        #expect(world.lookups == [["acme/api", "acme/web", "legacy/old-api"]])
        #expect(world.cloned.isEmpty)
        #expect(StartWorkRunnerTests.value(world.fake.call(0), "--repo-path") == "/dev/Acme/old-api")
        // No git command of ours: `origin` is not rewritten.
        #expect(world.fake.gitCalls.isEmpty)
    }

    /// The ticket's URL can be the old one, and the clone new.
    @Test func aTicketUnderTheOldNameFindsTheRenamedClone() async {
        let world = World(["/dev/Other": [Self.clone("/dev/Other/platform", "git@github.com:acme/platform.git")]])
        world.names = .success(["acme/api": "acme/platform", "acme/platform": "acme/platform"])
        let result = await world.runner([Self.claims, Self.other]).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("ok"))
        #expect(StartWorkRunnerTests.value(world.fake.call(0), "--repo-path") == "/dev/Other/platform")
        #expect(world.cloned.isEmpty)
    }

    @Test func aFailedLookupClonesNothing() async {
        let world = World(["/dev/Acme": [Self.clone("/dev/Acme/old-api", "git@github.com:legacy/old-api.git")]])
        world.names = .failure(StartWorkIOError("HTTP 401: Bad credentials"))
        let result = await world.runner([Self.claims]).run(StartWorkRequest(url: Self.url))
        #expect(result["step"] == .string("resolve_workspace"))
        #expect(result["message"]?.stringValue?.contains("lookup") == true)
        #expect(result["message"]?.stringValue?.contains("HTTP 401: Bad credentials") == true)
        #expect(Self.partialWorkspace(result) == "Acme")
        #expect(world.cloned.isEmpty)
    }

    // MARK: The other refusals

    @Test func theOtherRefusalsNeverLeadToAClone() async {
        let unreadable = Self.clone("/dev/x/api", nil, .unreadable(worktrees: ["/dev/Acme/api-1-a"]))
        let outside = Self.clone("/elsewhere/api", "git@github.com:acme/api.git", .throughWorktrees(["/dev/Acme/api-1-a"]))
        for (clone, text) in [(unreadable, "could not be read"), (outside, "is outside /dev")] {
            let world = World(["/dev/Acme": [clone]])
            let result = await world.runner([Self.claims]).run(StartWorkRequest(url: Self.url))
            #expect(result["message"]?.stringValue?.contains(text) == true)
            #expect(world.lookups.isEmpty && world.cloned.isEmpty)
        }
        let several = World([
            "/dev/Other": [Self.clone("/dev/Other/api", "git@github.com:acme/api.git")],
            "/dev/Third": [Self.clone("/dev/Third/api", "git@github.com:acme/api.git")],
        ])
        let result = await several.runner([Self.claims, Self.other, WorkspaceInfo(name: "Third")])
            .run(StartWorkRequest(url: Self.url))
        #expect(result["message"]?.stringValue?.contains("has clones in several workspaces") == true)
        #expect(several.lookups.isEmpty && several.cloned.isEmpty)
    }

    /// The same three, for a clone found by its old name.
    @Test func renamedClonesMeetTheSameRules() async {
        let outside = World(["/dev/Acme": [
            Self.clone("/elsewhere/old", "git@github.com:legacy/old.git", .throughWorktrees(["/dev/Acme/old-1-a"])),
        ]])
        let several = World([
            "/dev/Other": [Self.clone("/dev/Other/old", "git@github.com:legacy/old.git")],
            "/dev/Third": [Self.clone("/dev/Third/old", "git@github.com:legacy/old.git")],
        ])
        for (world, text) in [(outside, "is outside /dev"), (several, "has clones in several workspaces")] {
            world.names = .success(["acme/api": "acme/api", "legacy/old": "acme/api"])
            let result = await world.runner([Self.claims, Self.other, WorkspaceInfo(name: "Third")])
                .run(StartWorkRequest(url: Self.url))
            #expect(result["message"]?.stringValue?.contains(text) == true)
            #expect(world.cloned.isEmpty)
        }
    }

    // MARK: Together

    @Test func twoTicketsForOneRepoMakeOneClone() async {
        let world = World()
        let locks = StartWorkRepoLocks()
        // The first clone lands only once the second start waits for it.
        world.duringClone = { await Self.until { await locks.waiters("acme/api") == 1 } }
        let runner = world.runner([Self.claims], locks: locks)
        async let a = runner.run(StartWorkRequest(url: Self.url))
        async let b = runner.run(StartWorkRequest(url: "https://github.com/acme/api/issues/46"))
        let results = await [a, b]
        #expect(results.allSatisfy { $0["status"] == .string("ok") })
        #expect(world.cloned.count == 1)
        #expect(results.filter { $0["cloned_path"] != nil }.count == 1)
    }

    /// Three starts of one repo and three slots: the two that wait give their
    /// slots up, so another repo's start still runs.
    @Test func waitingForACloneHoldsNoDispatchSlot() async {
        let world = World()
        world.fake.setupResults = Array(repeating: Self.ok, count: 3)
        let otherRan = Flag()
        world.duringClone = { await Self.until { await otherRan.isSet } }
        let runner = world.runner([Self.claims])
        let log = Flag()
        let dispatcher = DeterministicDispatcher(io: .init(
            run: { request in
                if request.url.contains("/web/") {
                    await otherRan.set()
                    return ["status": .string("ok")]
                }
                return await runner.run(request)
            },
            sessionName: { _ in nil }, notify: { _, _, _ in }, log: { _ in },
            record: { outcome in if !outcome.ok { Task { await log.set() } } }))
        await dispatcher.start([45, 46, 47].map {
            DispatchRequest(url: "https://github.com/acme/api/issues/\($0)", origin: .auto)
        })
        await dispatcher.start([DispatchRequest(url: "https://github.com/acme/web/issues/1", origin: .auto)])
        await dispatcher.waitUntilIdle()
        #expect(await otherRan.isSet)
        #expect(await !log.isSet)
        #expect(world.cloned.count == 1)
    }

    // MARK: What a dispatch reports

    @Test func aCloneShowsInTheLogLineTheDispatchLogAndTheBrief() {
        let request = DispatchRequest(url: Self.url, origin: .auto)
        let ok = DispatchOutcome(request: request, result: [
            "status": .string("ok"), "session_id": .string(UUID().uuidString), "cloned_path": .string("/dev/Acme/api"),
        ])
        let failed = DispatchOutcome(request: request, result: [
            "status": .string("error"), "step": .string("fetch_ticket"), "message": .string("no"),
            "cloned_path": .string("/dev/Acme/api"),
        ])
        for outcome in [ok, failed] {
            #expect(DeterministicDispatcher.logLine(outcome).contains(" cloned /dev/Acme/api"))
            #expect(DispatchLogEntry(outcome: outcome).json.objectValue?["cloned_path"] == .string("/dev/Acme/api"))
        }
        #expect(DispatchFallback.brief(request: request, result: failed.result).contains("\"cloned_path\" : \"/dev/Acme/api\""))
        let plain = DispatchOutcome(request: request, result: ["status": .string("ok")])
        #expect(!DeterministicDispatcher.logLine(plain).contains("cloned"))
        #expect(DispatchLogEntry(outcome: plain).json.objectValue?["cloned_path"] == .null)
    }

    /// Entries written before this field still read.
    @Test func anOlderDispatchLogEntryDecodes() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let entry = try decoder.decode(DispatchLogEntry.self, from: Data(
            #"{"id":"11111111-1111-1111-1111-111111111111","at":"2026-12-20T18:00:00Z","url":"u","origin":"board","explore":false,"status":"ok"}"#.utf8))
        #expect(entry.clonedPath == nil)
    }

    // MARK: GitHub's answer

    private static func run(_ stdout: String, _ stderr: String = "", exit: Int32 = 0) -> StartWorkSetupRun {
        StartWorkSetupRun(exitCode: exit, stdout: stdout, stderr: stderr)
    }

    @Test func theLookupReadsRenamesAndMissingRepos() async throws {
        // As `gh` printed it for a renamed, a missing and a current repo.
        let answer = #"{"data":{"r0":{"nameWithOwner":"tanzaterra/Tanzaterra"},"r1":null,"r2":{"nameWithOwner":"corveil/crow"}},"errors":[{"type":"NOT_FOUND","path":["r1"],"message":"Could not resolve to a Repository"}]}gh: Could not resolve to a Repository"#
        let slugs = ["radiusmethod/tanzaterra", "corveil/nope", "corveil/crow"]
        let names = await StartWorkRepoNames.live(slugs) { args in
            #expect(args.last?.contains(#"r0:repository(owner:"radiusmethod",name:"tanzaterra"){nameWithOwner}"#) == true)
            return Self.run(answer, exit: 1)
        }
        #expect(try names.get() == ["radiusmethod/tanzaterra": "tanzaterra/tanzaterra", "corveil/crow": "corveil/crow"])
    }

    @Test func anyOtherAnswerFailsTheLookup() {
        let answers = [
            Self.run("", "error connecting to api.github.com", exit: 1),
            Self.run(#"{"message":"Bad credentials","status":"401"}"#, "gh: Bad credentials (HTTP 401)", exit: 1),
            Self.run(#"{"data":{"r0":null},"errors":[{"type":"FORBIDDEN","path":["r0"],"message":"SAML"}]}"#, exit: 1),
            Self.run(#"{"data":{"r0":null}}"#),
        ]
        for answer in answers {
            #expect(throws: StartWorkIOError.self) { try StartWorkRepoNames.parse(answer, slugs: ["a/b"]).get() }
        }
    }

    @Test func onlyPlainSlugsAreAsked() {
        #expect(StartWorkRepoNames.isAskable("acme/api"))
        for slug in ["group/sub/api", "acme", "acme/a\"b", "/api"] { #expect(!StartWorkRepoNames.isAskable(slug)) }
    }

    // MARK: The cloner, on real folders

    /// A throwaway workspace folder, and a cloner whose `gh` is a script.
    private struct Folder {
        let path: String
        init() throws {
            path = FileManager.default.temporaryDirectory.appendingPathComponent("repo-clone-\(UUID().uuidString)/Acme").path
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        func remove() { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        var contents: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted() }

        /// `$1` is where to clone to.
        static func cloner(_ script: String, limit: Duration = .seconds(30)) -> StartWorkRepoCloner {
            StartWorkRepoCloner(limit: limit) { _, path in
                await StartWorkProcess.run(["sh", "-c", script, "sh", path], cwd: nil, killOnCancel: true)
            }
        }
        static let makeRepo = "git init -q \"$1\" && git -C \"$1\" remote add origin https://github.com/acme/api.git"
    }

    @Test func aCloneMovesIntoPlaceWhole() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        // An earlier, interrupted clone of the same repo, and another repo's
        // clone that is running now.
        let stale = "\(folder.path)/.crow-clones/acme/api/dead"
        let running = "\(folder.path)/.crow-clones/acme/web/live"
        for dir in [stale, running] { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        let destination = "\(folder.path)/api"
        let cloner = StartWorkRepoCloner { _, path in
            #expect(path.hasPrefix("\(folder.path)/.crow-clones/acme/api/"))
            #expect(!StartWorkRepoCloner.isTaken(destination))
            #expect(!StartWorkRepoCloner.isTaken(stale))
            return await StartWorkProcess.run(["sh", "-c", Folder.makeRepo, "sh", path], cwd: nil)
        }
        try await cloner.clone("acme/api", into: folder.path, as: "api").get()
        let scanned = StartWorkCloneScan.scan(folder.path)
        #expect(scanned.map(\.path) == [destination])
        #expect(scanned.first?.remote?.slug == "acme/api")
        #expect(StartWorkRepoCloner.isTaken(running))
        try FileManager.default.removeItem(atPath: "\(folder.path)/.crow-clones")
        try await Folder.cloner(Folder.makeRepo).clone("acme/api", into: folder.path, as: "api-2").get()
        #expect(folder.contents == ["api", "api-2"])
    }

    @Test func whateverIsAtTheDestinationStays() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let fm = FileManager.default
        try fm.createDirectory(atPath: "\(folder.path)/empty", withIntermediateDirectories: true)
        try "mine".write(toFile: "\(folder.path)/file", atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: "\(folder.path)/dangling", withDestinationPath: "/nowhere-\(UUID().uuidString)")
        for name in ["empty", "file", "dangling"] {
            let result = await Folder.cloner("exit 9").clone("acme/api", into: folder.path, as: name)
            #expect(throws: StartWorkRepoCloner.takenError("\(folder.path)/\(name)")) { try result.get() }
        }
        // And one that appears while the clone runs, an empty folder too.
        let late = await Folder.cloner("\(Folder.makeRepo) && mkdir '\(folder.path)/api'")
            .clone("acme/api", into: folder.path, as: "api")
        #expect(throws: StartWorkRepoCloner.takenError("\(folder.path)/api")) { try late.get() }
        #expect(try fm.contentsOfDirectory(atPath: "\(folder.path)/api").isEmpty)
        #expect(folder.contents == ["api", "dangling", "empty", "file"])
    }

    @Test func aFailedOrTimedOutCloneLeavesNothing() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let token = "ghp_" + String(repeating: "a", count: 36)
        let failed = await Folder.cloner(
            "mkdir \"$1\"; echo \"fatal: unable to access 'https://me:\(token)@github.com/acme/api.git/': \(token) denied\" >&2; exit 128"
        ).clone("acme/api", into: folder.path, as: "api")
        let error = #expect(throws: StartWorkIOError.self) { try failed.get() }
        #expect(error?.description
            == "gh repo clone exited 128: fatal: unable to access 'https://github.com/acme/api.git/': [REDACTED] denied")
        #expect(folder.contents.isEmpty)

        let started = ContinuousClock.now
        let slow = await Folder.cloner("mkdir \"$1\"; exec sleep 60", limit: .milliseconds(300))
            .clone("acme/api", into: folder.path, as: "api")
        #expect(throws: StartWorkIOError.self) { try slow.get() }
        #expect(ContinuousClock.now - started < .seconds(30))
        #expect(folder.contents.isEmpty)

        let wrong = await Folder.cloner("git init -q \"$1\"").clone("acme/api", into: folder.path, as: "api")
        #expect(throws: StartWorkIOError.self) { try wrong.get() }
        #expect(folder.contents.isEmpty)

        try await Folder.cloner(Folder.makeRepo).clone("acme/api", into: folder.path, as: "api").get()
        #expect(folder.contents == ["api"])
    }

    /// Work that ignores being cancelled isn't waited for.
    @Test func theLimitHoldsForWorkThatWontStop() async {
        let stuck = Flag()
        let result = await StartWorkTimeLimit.run(.milliseconds(20), grace: .milliseconds(20)) {
            await Self.until { await stuck.isSet }
            return 1
        }
        #expect(result == nil)
        await stuck.set()
        #expect(await StartWorkTimeLimit.run(.seconds(30)) { 1 } == 1)
    }

    /// Polls, for at most 20 s, even in a cancelled task.
    static func until(_ condition: @Sendable () async -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(20)
        while await !condition(), ContinuousClock.now < deadline {
            if (try? await Task.sleep(for: .milliseconds(5))) == nil { await Task.yield() }
        }
    }
}

private actor Flag {
    private(set) var isSet = false
    func set() { isSet = true }
}
