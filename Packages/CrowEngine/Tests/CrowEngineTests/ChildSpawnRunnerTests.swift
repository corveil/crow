import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowEngine

/// crow#1823: `ChildSpawnRunner` against real git repositories in a temp
/// folder (ADR 0012): a bare `origin`, a clone in the workspace folder, and a
/// fixture in place of `gh pr view`. Covers every refusal the ticket names,
/// the worktree it makes for a task and for a PR, the takeover of a parent's
/// worktree, and that a local branch with commits is never deleted.
@Suite("Spawn child: runner (crow#1823)")
@MainActor
final class ChildSpawnRunnerTests {
    let root: String
    let devRoot: String
    let workspaceDir: String
    let origin: String
    let clone: String
    let appState = AppState()
    let store: JSONStore
    var prs: [Int: ChildSpawnPR] = [:]

    init() async throws {
        let base = StartWorkCloneScan.realPath(FileManager.default.temporaryDirectory.path)
        root = "\(base)/crow-1823-\(UUID().uuidString)"
        devRoot = "\(root)/dev"
        workspaceDir = "\(devRoot)/Corveil"
        origin = "\(root)/origin/widgets.git"
        clone = "\(workspaceDir)/widgets"
        try FileManager.default.createDirectory(atPath: workspaceDir, withIntermediateDirectories: true)
        store = JSONStore(directory: URL(fileURLWithPath: "\(root)/store"))

        let seed = "\(root)/seed"
        try FileManager.default.createDirectory(atPath: seed, withIntermediateDirectories: true)
        try await git(["init", "-q", "-b", "main"], seed)
        try "widgets\n".write(toFile: "\(seed)/README.md", atomically: true, encoding: .utf8)
        try await git(["add", "README.md"], seed)
        try await git(["commit", "-q", "-m", "first"], seed)
        try await git(["init", "-q", "--bare", "-b", "main", origin], root)
        try await git(["push", "-q", origin, "main"], seed)
        try await git(["clone", "-q", origin, clone], root)
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    // MARK: Helpers

    @discardableResult
    private func git(_ args: [String], _ cwd: String) async throws -> String {
        let quiet = ["-c", "user.name=Crow Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                     "-c", "core.hooksPath=/dev/null"]
        switch await StartWorkProcess.output(["git"] + quiet + args, cwd: cwd) {
        case .success(let out): return out
        case .failure(let error): throw error
        }
    }

    /// Push a branch with one commit of its own to origin, from a scratch
    /// worktree that is removed again.
    private func pushBranch(_ branch: String) async throws {
        let scratch = "\(root)/scratch-\(UUID().uuidString)"
        try await git(["worktree", "add", "-q", "-b", branch, scratch, "origin/main"], clone)
        try "\(branch)\n".write(toFile: "\(scratch)/\(UUID().uuidString).txt", atomically: true, encoding: .utf8)
        try await git(["add", "-A"], scratch)
        try await git(["commit", "-q", "-m", branch], scratch)
        try await git(["push", "-q", "origin", branch], scratch)
        try await git(["worktree", "remove", "--force", scratch], clone)
        try await git(["branch", "-q", "-D", branch], clone)
    }

    private func config(
        sdk: Bool = true, autoWork: Bool = false, cap: Int = 5
    ) -> AppConfig {
        var config = AppConfig(workspaces: [WorkspaceInfo(name: "Corveil", alwaysInclude: ["acme/widgets"])])
        config.sdkRuntime = SDKRuntimeSettings(enabled: sdk, byKind: ["work": .sdk])
        config.coderViewAutoPermissionMode = autoWork
        config.defaults.maxLiveChildren = cap
        return config
    }

    private func runner(
        _ config: AppConfig, promptWriteFails: Bool = false, git: WorktreeSessionSettings.Git? = nil,
        fetchGate: ChildSpawnFetchGate = ChildSpawnFetchGate(retryDelayNanoseconds: 0),
        host: AgentRuntimeStatus? = nil
    ) -> ChildSpawnRunner {
        let clonePath = clone
        let prs = self.prs
        let realGit: WorktreeSessionSettings.Git = { args, cwd in await StartWorkProcess.output(["git"] + args, cwd: cwd) }
        let io = ChildSpawnIO(
            git: git ?? realGit,
            fetchPR: { slug, number in
                guard slug.lowercased() == "acme/widgets", let pr = prs[number] else {
                    return .failure(StartWorkIOError("no PR \(slug)#\(number)"))
                }
                return .success(pr)
            },
            listClones: { dir in
                guard FileManager.default.fileExists(atPath: "\(dir)/widgets") else { return [] }
                return [StartWorkClone(
                    name: "widgets", path: clonePath,
                    remote: StartWorkRemote(host: "github.com", slug: "acme/widgets"))]
            },
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            writeFile: { path, contents in
                if promptWriteFails { throw StartWorkIOError("disk full") }
                try FileManager.default.createDirectory(
                    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try contents.write(toFile: path, atomically: true, encoding: .utf8)
            })
        return ChildSpawnRunner(
            devRoot: devRoot, config: config, io: io, claims: StartWorkClaims(), fetchGate: fetchGate,
            sdkHost: { host })
    }

    /// A new commit on origin's main, so the clone's next fetch moves
    /// `refs/remotes/origin/main`: what makes two overlapping fetches fail.
    private func moveOriginMain() async throws {
        let seed = "\(root)/seed"
        try "\(UUID().uuidString)\n".write(toFile: "\(seed)/moved.txt", atomically: true, encoding: .utf8)
        try await git(["add", "-A"], seed)
        try await git(["commit", "-q", "-m", "moved"], seed)
        try await git(["push", "-q", origin, "main"], seed)
    }

    /// A parent work session whose primary worktree is the clone itself.
    @discardableResult
    private func addParent(mode: String? = "plan", model: String? = nil, effort: String? = nil) -> Session {
        let parent = Session(
            name: "crow-1823-parent", agentPermissionMode: mode, agentModel: model, agentEffort: effort)
        appState.sessions.append(parent)
        appState.worktrees[parent.id] = [SessionWorktree(
            sessionID: parent.id, repoName: "widgets", repoPath: clone, worktreePath: clone, branch: "main",
            isPrimary: true)]
        return parent
    }

    private func refusal(
        _ request: ChildSpawnRequest, config: AppConfig
    ) async -> ChildSpawnRefusal? {
        do {
            _ = try await runner(config).run(request, appState: appState, store: store)
            return nil
        } catch let refusal as ChildSpawnRefusal {
            return refusal
        } catch {
            Issue.record("unexpected error \(error)")
            return nil
        }
    }

    /// A task with no parent, as the web UI's New sends
    /// it (crow#1834): the workspace named, since there is no parent's.
    private func topLevelTask(_ text: String = "Split the settings migration") -> ChildSpawnRequest {
        ChildSpawnRequest(parentSessionID: nil, workspace: "Corveil", work: .task(repo: "widgets", text: text))
    }

    private func pr(_ number: Int, head: String, state: String = "OPEN", fork: Bool = false) -> ChildSpawnPR {
        ChildSpawnPR(
            number: number, state: state, title: "Fix the flaky upload", headRefName: head, isCrossRepository: fork,
            url: "https://github.com/acme/widgets/pull/\(number)")
    }

    private func task(_ parent: Session?, _ text: String = "Split the settings migration", repo: String = "widgets")
        -> ChildSpawnRequest {
        ChildSpawnRequest(parentSessionID: parent?.id, work: .task(repo: repo, text: text))
    }

    // MARK: Refusals

    @Test func theSDKRuntimeOffRefusesNamingTheSetting() async {
        let parent = addParent()
        let refusal = await refusal(task(parent), config: config(sdk: false))
        #expect(refusal?.code == "sdk_runtime_off")
        #expect(refusal?.message.contains("crow agents set --sdk-runtime true --work-runtime sdk") == true)
    }

    @Test func aRepoNotClonedInTheWorkspaceIsRefusedNamingThePath() async {
        let parent = addParent()
        let refusal = await refusal(task(parent, repo: "gadgets"), config: config())
        #expect(refusal?.code == "repo_not_cloned")
        #expect(refusal?.message.contains("\(workspaceDir)/gadgets") == true)
    }

    @Test func aForkPRIsRefused() async {
        let parent = addParent()
        prs[7] = pr(7, head: "fork-branch", fork: true)
        let refusal = await refusal(
            ChildSpawnRequest(parentSessionID: parent.id, work: .pr(url: "https://github.com/acme/widgets/pull/7")),
            config: config())
        #expect(refusal?.code == "pr_fork")
    }

    @Test func aClosedPRIsRefused() async {
        let parent = addParent()
        prs[7] = pr(7, head: "done", state: "MERGED")
        let refusal = await refusal(
            ChildSpawnRequest(parentSessionID: parent.id, work: .pr(url: "https://github.com/acme/widgets/pull/7")),
            config: config())
        #expect(refusal?.code == "pr_not_open")
    }

    @Test func aPRAnotherLiveSessionHoldsIsRefused() async {
        let parent = addParent()
        let holder = Session(name: "holder")
        appState.sessions.append(holder)
        appState.links[holder.id] = [SessionLink(
            sessionID: holder.id, label: "PR #7", url: "https://github.com/acme/widgets/pull/7", linkType: .pr)]
        prs[7] = pr(7, head: "fix-upload")
        let refusal = await refusal(
            ChildSpawnRequest(parentSessionID: parent.id, work: .pr(url: "https://github.com/ACME/widgets/pull/7/files")),
            config: config())
        #expect(refusal?.code == "pr_held")
        #expect(refusal?.message.contains("holder") == true)
    }

    @Test func theSixthLiveChildIsRefused() async {
        let parent = addParent()
        for i in 0..<2 { appState.sessions.append(Session(name: "child-\(i)", parentSessionID: parent.id, notifyParent: true)) }
        let refusal = await refusal(task(parent), config: config(cap: 2))
        #expect(refusal?.code == "child_cap")
        #expect(refusal?.message.contains("child-0") == true)
        #expect(refusal?.message.contains("child-1") == true)
    }

    /// Review of #2012: tickets a Manager started leave its cap alone.
    @Test func ticketSessionsLeaveRoomForAChild() async throws {
        let parent = addParent()
        for i in 0..<5 { appState.sessions.append(Session(name: "ticket-\(i)", parentSessionID: parent.id)) }
        let spawned = try await runner(config(cap: 1)).run(task(parent), appState: appState, store: store)
        #expect(appState.sessions.first { $0.id == spawned.sessionID }?.isSpawnedChild == true)
        // The one it started fills a cap of 1.
        #expect(await refusal(task(parent), config: config(cap: 1))?.code == "child_cap")
    }

    @Test func aPathOutsideTheWorkspaceIsRefused() throws {
        let runner = runner(config())
        #expect(throws: ChildSpawnRefusal.self) { try runner.validatePath("\(self.devRoot)/not-a-workspace/widgets-x") }
        #expect(throws: ChildSpawnRefusal.self) { try runner.validatePath("\(self.workspaceDir)/nested/widgets-x") }
        #expect(throws: ChildSpawnRefusal.self) { try runner.validatePath("\(self.root)/elsewhere/widgets-x") }
        try runner.validatePath("\(workspaceDir)/widgets-x")
    }

    @Test func aBranchCheckedOutOutsideTheParentIsRefusedNamingThePath() async throws {
        let parent = addParent()
        try await pushBranch("fix-upload")
        let elsewhere = "\(workspaceDir)/widgets-someone-else"
        try await git(["worktree", "add", "-q", elsewhere, "fix-upload"], clone)
        prs[7] = pr(7, head: "fix-upload")
        let refusal = await refusal(
            ChildSpawnRequest(parentSessionID: parent.id, work: .pr(url: "https://github.com/acme/widgets/pull/7")),
            config: config())
        #expect(refusal?.code == "branch_checked_out")
        #expect(refusal?.message.contains(elsewhere) == true)
    }

    @Test func theParentsPrimaryWorktreeIsNotTakenOver() async throws {
        let parent = addParent()
        try await pushBranch("fix-upload")
        try await git(["checkout", "-q", "fix-upload"], clone)
        prs[7] = pr(7, head: "fix-upload")
        let refusal = await refusal(
            ChildSpawnRequest(parentSessionID: parent.id, work: .pr(url: "https://github.com/acme/widgets/pull/7")),
            config: config())
        #expect(refusal?.code == "parent_primary")
        #expect(refusal?.message.contains("it is the parent's own PR") == true)
    }

    /// crow#1833: a parent that already holds a PR opened a second one on a
    /// new branch in its primary worktree. The refusal says what blocks it
    /// and how to clear it, and once cleared the child gets its own worktree.
    @Test func aSecondPROnTheParentsPrimaryWorktreeSaysHowToFreeIt() async throws {
        let parent = addParent()
        appState.links[parent.id] = [SessionLink(
            sessionID: parent.id, label: "PR #3", url: "https://github.com/acme/widgets/pull/3", linkType: .pr)]
        try await pushBranch("fix-upload")
        try await git(["checkout", "-q", "fix-upload"], clone)
        prs[7] = pr(7, head: "fix-upload")
        let request = ChildSpawnRequest(
            parentSessionID: parent.id, work: .pr(url: "https://github.com/acme/widgets/pull/7"))
        let refusal = await refusal(request, config: config())
        #expect(refusal?.code == "parent_primary")
        let message = try #require(refusal?.message)
        #expect(!message.contains("it is the parent's own PR"))
        #expect(message.contains("whose own PR is https://github.com/acme/widgets/pull/3"))
        #expect(message.contains("`git -C \(clone) switch main`"))
        #expect(message.contains("spawn again"))

        // Switched back, as the message says: the child gets its own worktree.
        try await git(["checkout", "-q", "main"], clone)
        let spawned = try await runner(config()).run(request, appState: appState, store: store)
        #expect(spawned.result["took_over_worktree"] == .bool(false))
        let path = "\(workspaceDir)/\(ChildSpawn.prDirectory(repo: "widgets", number: 7, title: "Fix the flaky upload"))"
        #expect(spawned.result["worktree_path"] == .string(path))
    }

    /// The switch-back command can be pasted as it is: a path with a space,
    /// or a quote, is single-quoted; a plain one stays bare.
    @Test func theSwitchBackCommandQuotesAPathThatNeedsIt() {
        let parent = Session(name: "app-work", kind: .work)
        let links = [parent.id: [SessionLink(
            sessionID: parent.id, label: "PR #3", url: "https://github.com/acme/widgets/pull/3", linkType: .pr)]]
        let pr = ChildSpawnPR(
            number: 7, state: "OPEN", title: "Fix", headRefName: "fix-upload", isCrossRepository: false,
            url: "https://github.com/acme/widgets/pull/7")
        func message(_ path: String) -> String {
            let worktree = SessionWorktree(
                sessionID: parent.id, repoName: "widgets", repoPath: path, worktreePath: path, branch: "main",
                isPrimary: true)
            return ChildSpawnRunner.parentPrimaryMessage(
                pr: pr, worktree: worktree, parent: parent, links: links, prKey: ChildSpawn.prKey(pr.url) ?? "")
        }
        #expect(message("/Users/me/Dev/Corveil/widgets").contains("`git -C /Users/me/Dev/Corveil/widgets switch main`"))
        #expect(message("/Users/me/My Projects/widgets").contains("`git -C '/Users/me/My Projects/widgets' switch main`"))
        #expect(message("/Users/me/it's/widgets").contains("`git -C '/Users/me/it'\\''s/widgets' switch main`"))
    }

    // MARK: Task

    @Test func aTaskGetsAWorktreeOffTheDefaultBranchAndASessionUnderItsParent() async throws {
        let parent = addParent(mode: "plan", model: "claude-opus-5-5", effort: "high")
        let spawned = try await runner(config(autoWork: true)).run(task(parent), appState: appState, store: store)

        let slug = ChildSpawn.taskSlug("Split the settings migration")
        let path = "\(workspaceDir)/widgets-\(slug)"
        #expect(spawned.result["worktree_path"] == .string(path))
        #expect(spawned.result["branch"] == .string("feature/\(slug)"))
        #expect(spawned.result["parent_session_id"] == .string(parent.id.uuidString))
        #expect(spawned.result["took_over_worktree"] == .bool(false))
        #expect(spawned.result["notify_parent"] == .bool(true), "child notices are on by default (crow#1831)")
        #expect(spawned.result["warning"] == nil)
        #expect(spawned.result["pr_link_id"] == nil)
        // The work default is auto, but the parent is in plan.
        #expect(spawned.result["permission_mode"] == .string("plan"))
        #expect(spawned.prompt.hasPrefix("Split the settings migration"))
        // The rule offers a child for a second PR.
        #expect(spawned.prompt.hasSuffix(ChildSpawn.onePRRule(repo: "widgets")))

        let child = try #require(appState.sessions.first { $0.id == spawned.sessionID })
        #expect(child.kind == .work)
        #expect(child.ticketURL == nil)
        #expect(child.parentSessionID == parent.id)
        #expect(child.notifyParent == true)
        #expect(child.notifiesParent)
        #expect(child.agentKind == .claudeCode)
        #expect(child.agentRuntime == .sdk)
        #expect(child.agentPermissionMode == "plan")
        #expect(child.agentModel == "claude-opus-5-5")
        #expect(child.agentEffort == "high")
        let row = try #require(appState.worktrees[child.id]?.first)
        #expect(row.isPrimary && row.worktreePath == path && row.branch == "feature/\(slug)")
        #expect(store.data.sessions.contains { $0.id == child.id })
        #expect(store.data.worktrees.contains { $0.id == row.id })

        let head = try await git(["rev-parse", "--abbrev-ref", "HEAD"], path)
        #expect(head.trimmingCharacters(in: .whitespacesAndNewlines) == "feature/\(slug)")
        let upstream = try? await git(["rev-parse", "--abbrev-ref", "@{upstream}"], path)
        #expect(upstream == nil, "a task branch tracks nothing, so a push can't land on main")
        let settings = try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: "\(path)/.claude/settings.local.json"))) as? [String: Any]
        let env = settings?["env"] as? [String: String]
        #expect(env?["CROW_SESSION_ID"] == child.id.uuidString)
        let prompt = try String(contentsOfFile: try #require(spawned.result["prompt_path"]?.stringValue), encoding: .utf8)
        #expect(prompt == spawned.prompt)
    }

    /// crow#1834: a task with no parent is a top-level ticketless session named
    /// after its worktree, briefed with the prompt as typed and the one-PR
    /// rule.
    @Test func aTaskWithNoParentStartsATopLevelTicketlessSession() async throws {
        let spawned = try await runner(config())
            .run(topLevelTask("Fix the font on the login page"), appState: appState, store: store)

        let slug = ChildSpawn.taskSlug("Fix the font on the login page")
        #expect(spawned.result["worktree_path"] == .string("\(workspaceDir)/widgets-\(slug)"))
        #expect(spawned.result["parent_session_id"] == .null)
        #expect(spawned.result["name"] == .string("widgets-\(slug)"))
        #expect(spawned.prompt.hasPrefix("Fix the font on the login page\n"))
        #expect(spawned.prompt.hasSuffix(ChildSpawn.onePRRule(repo: "widgets")))
        let session = try #require(appState.sessions.first { $0.id == spawned.sessionID })
        #expect(session.kind == .work)
        #expect(session.ticketURL == nil)
        #expect(session.parentSessionID == nil)
        #expect(session.name == "widgets-\(slug)")
    }

    /// crow#1988: New's choice of model, effort and mode is the session's.
    @Test func theChosenOptionsAreTheSessions() async throws {
        var request = topLevelTask()
        request.choice = AgentStartChoice(agent: .claudeCode, model: "opus", effort: "high", permissionMode: "acceptEdits")
        let spawned = try await runner(config(autoWork: true)).run(request, appState: appState, store: store)
        let session = try #require(appState.sessions.first { $0.id == spawned.sessionID })
        #expect(session.currentAgentModel == "opus")
        #expect(session.currentAgentEffort == "high")
        #expect(session.agentPermissionMode == "acceptEdits")
        #expect(spawned.result["agent_kind"] == .string("claude-code"))
    }

    @Test func codexIsStartedWhereThisHostRunsIt() async throws {
        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        let host = AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "codex"]),
            node: ok, claude: ok, codex: AgentRuntimeComponentStatus(found: true, version: "0.171.0", ok: true))
        var request = topLevelTask()
        request.choice = AgentStartChoice(agent: .codex, effort: "high")
        let spawned = try await runner(config(), host: host).run(request, appState: appState, store: store)
        let session = try #require(appState.sessions.first { $0.id == spawned.sessionID })
        #expect(session.agentKind == .codex)
        #expect(session.agentRuntime == .sdk)
        #expect(session.currentAgentEffort == "high")
        #expect(spawned.result["agent_kind"] == .string("codex"))
    }

    /// crow#2044: Antigravity starts where this host runs it, and is refused
    /// in a workspace with a gateway before the child has a worktree or a
    /// session: for a task and for a PR.
    @Test func antigravityIsStartedExceptBehindAGateway() async throws {
        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        let host = AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "antigravity"]),
            node: ok, claude: ok, antigravity: ok)
        var routed = config()
        routed.workspaces[0].gateway = WorkspaceGateway(
            baseURL: "https://gw.example", customHeaders: ["x-citadel-api-key": "sk-citadel-TESTTESTTEST"])
        try await pushBranch("feature/pr-7")
        prs[7] = pr(7, head: "feature/pr-7")
        let before = try await git(["worktree", "list"], clone)
        for work in [
            ChildSpawnRequest.Work.task(repo: "widgets", text: "Split it"),
            .pr(url: "https://github.com/acme/widgets/pull/7"),
        ] {
            var request = ChildSpawnRequest(parentSessionID: nil, workspace: "Corveil", work: work)
            request.choice = AgentStartChoice(agent: .antigravity)
            let refusal = await #expect(throws: ChildSpawnRefusal.self) {
                _ = try await runner(routed, host: host).run(request, appState: appState, store: store)
            }
            #expect(refusal?.code == "agent" && refusal?.message.contains("through a gateway") == true)
            #expect(refusal?.message.contains("TESTTEST") == false)
        }
        #expect(appState.sessions.isEmpty)
        #expect(try await git(["worktree", "list"], clone) == before)

        var request = topLevelTask()
        request.choice = AgentStartChoice(agent: .antigravity)
        let spawned = try await runner(config(), host: host).run(request, appState: appState, store: store)
        let session = try #require(appState.sessions.first { $0.id == spawned.sessionID })
        #expect(session.agentKind == .antigravity && session.agentRuntime == .sdk)
    }

    /// Refused before anything is created: a Codex this host can't start, an
    /// effort there is none of, and more autonomy than the parent has.
    @Test func aChoiceItCantUseIsRefused() async throws {
        let parent = addParent(mode: "plan")
        var codex = topLevelTask()
        codex.choice = AgentStartChoice(agent: .codex)
        #expect(await refusal(codex, config: config())?.code == "agent")
        var effort = topLevelTask()
        effort.choice = AgentStartChoice(effort: "enormous")
        #expect(await refusal(effort, config: config())?.code == "agent")
        var mode = task(parent)
        mode.choice = AgentStartChoice(permissionMode: "auto")
        #expect(await refusal(mode, config: config())?.code == "permission_mode")
        #expect(appState.sessions.count == 1)
    }

    // MARK: Overlapping starts (crow#1834)

    /// The sidebar's ⌘/Ctrl+Enter sends starts in one repo back to back, and
    /// a spawn with no parent takes no RPC lane. Both must start, after origin
    /// moved, and their fetches in the shared clone must never overlap.
    @Test func twoStartsInOneRepoSentTogetherBothStartAndNeverFetchAtOnce() async throws {
        try await moveOriginMain()
        let fetches = FetchOverlap()
        let r = runner(config(), git: { args, cwd in
            guard args.first == "fetch" else { return await StartWorkProcess.output(["git"] + args, cwd: cwd) }
            fetches.begin()
            // Long enough that, unqueued, the other start's fetch would begin
            // before this one ends.
            try? await Task.sleep(nanoseconds: 150_000_000)
            let result = await StartWorkProcess.output(["git"] + args, cwd: cwd)
            fetches.end()
            return result
        })
        let appState = self.appState
        let store = self.store
        let first = Task { try await r.run(self.topLevelTask("Fix the font on the login page"), appState: appState, store: store) }
        let second = Task { try await r.run(self.topLevelTask("Add a dark mode toggle"), appState: appState, store: store) }
        let a = try await first.value
        let b = try await second.value

        #expect(a.sessionID != b.sessionID)
        #expect(fetches.started == 2)
        #expect(fetches.mostAtOnce == 1)
        let branches = try await git(["branch", "--format=%(refname:short)"], clone)
        #expect(branches.contains("feature/\(ChildSpawn.taskSlug("Fix the font on the login page"))"))
        #expect(branches.contains("feature/\(ChildSpawn.taskSlug("Add a dark mode toggle"))"))
    }

    /// A fetch that meets a ref lock a git outside crowd holds is tried once
    /// more, and the start goes on. The second message is what's left of
    /// git's when the 300-character tail cuts off `cannot lock ref`.
    @Test(arguments: [
        "git exited 1: error: cannot lock ref 'refs/remotes/origin/main': is at 1111 but expected 2222",
        "git exited 1: s at 1111 but expected 2222\nFrom /tmp/origin/widgets\n ! 2222..1111  main       -> "
            + "origin/main  (unable to update local ref)",
    ])
    func aFetchThatMeetsARefLockIsTriedOnceMore(_ lockError: String) async throws {
        let fetches = FetchOverlap()
        let r = runner(config(), git: { args, cwd in
            if args.first == "fetch" {
                fetches.begin()
                defer { fetches.end() }
                if fetches.started == 1 { return .failure(StartWorkIOError(lockError)) }
            }
            return await StartWorkProcess.output(["git"] + args, cwd: cwd)
        })
        let spawned = try await r.run(topLevelTask(), appState: appState, store: store)
        #expect(fetches.started == 2)
        #expect(appState.sessions.contains { $0.id == spawned.sessionID })
    }

    /// A fetch stuck on a dead connection is stopped at the gate's limit: its
    /// spawn is refused saying so, and the next start in the clone isn't held.
    @Test func aStuckFetchIsRefusedAndDoesNotHoldTheNextStart() async throws {
        let fetches = FetchOverlap()
        let r = runner(
            config(),
            git: { args, cwd in
                if args.first == "fetch" {
                    fetches.begin()
                    defer { fetches.end() }
                    if fetches.started == 1 {
                        try? await Task.sleep(nanoseconds: 30_000_000_000)
                        return .success("")
                    }
                }
                return await StartWorkProcess.output(["git"] + args, cwd: cwd)
            },
            // Five seconds: well short of the stuck fetch's thirty, and long
            // enough for the next start's real fetch even under a loaded build.
            fetchGate: ChildSpawnFetchGate(retryDelayNanoseconds: 0, limitNanoseconds: 5_000_000_000))
        let appState = self.appState
        let store = self.store
        let started = Date()
        let stuck = Task { try await r.run(self.topLevelTask("Fix the font on the login page"), appState: appState, store: store) }
        try await Task.sleep(nanoseconds: 100_000_000)
        let next = Task { try await r.run(self.topLevelTask("Add a dark mode toggle"), appState: appState, store: store) }

        do {
            _ = try await stuck.value
            Issue.record("expected the stuck fetch's spawn to be refused")
        } catch let refusal as ChildSpawnRefusal {
            #expect(refusal.code == "git")
            #expect(refusal.message.contains("didn't finish within 5s, so it was stopped"))
        }
        let spawned = try await next.value
        #expect(appState.sessions.contains { $0.id == spawned.sessionID })
        #expect(Date().timeIntervalSince(started) < 20)
    }

    /// Any other fetch failure is a refusal at once, not tried again.
    @Test func aFetchThatFailsForAnotherReasonIsRefusedWithoutARetry() async {
        let before = appState.sessions.count
        let fetches = FetchOverlap()
        let r = runner(config(), git: { args, cwd in
            if args.first == "fetch" {
                fetches.begin()
                defer { fetches.end() }
                return .failure(StartWorkIOError("git exited 128: fatal: Could not read from remote repository."))
            }
            return await StartWorkProcess.output(["git"] + args, cwd: cwd)
        })
        do {
            _ = try await r.run(topLevelTask(), appState: appState, store: store)
            Issue.record("expected a refusal")
        } catch let refusal as ChildSpawnRefusal {
            #expect(refusal.code == "git")
        } catch {
            Issue.record("unexpected error \(error)")
        }
        #expect(fetches.started == 1)
        #expect(appState.sessions.count == before)
    }

    // crow#1831: `--no-notify` (`notify: false`) is stored on the child, which then sends its parent no notices.
    @Test func noNotifyIsStoredOnTheChild() async throws {
        let parent = addParent()
        var request = task(parent, "Regenerate the fixtures")
        request.notifyParent = false
        let spawned = try await runner(config(autoWork: true)).run(request, appState: appState, store: store)
        #expect(spawned.result["notify_parent"] == .bool(false))
        let child = try #require(appState.sessions.first { $0.id == spawned.sessionID })
        #expect(child.notifyParent == false)
        #expect(!child.notifiesParent)
    }

    @Test func aTakenNameStepsToTheNextSuffix() async throws {
        let parent = addParent()
        let slug = ChildSpawn.taskSlug("Split the settings migration")
        // -1 is a folder already, -2's branch is on origin: the child gets -3.
        try FileManager.default.createDirectory(
            atPath: "\(workspaceDir)/widgets-\(slug)", withIntermediateDirectories: true)
        try await pushBranch("feature/\(slug)-2")
        let spawned = try await runner(config()).run(task(parent), appState: appState, store: store)
        #expect(spawned.result["branch"] == .string("feature/\(slug)-3"))
        #expect(spawned.result["worktree_path"] == .string("\(workspaceDir)/widgets-\(slug)-3"))
    }

    // MARK: PR

    @Test func aPRGetsAWorktreeOnItsBranchAndThePRLinkAtCreation() async throws {
        let parent = addParent()
        try await pushBranch("fix-upload")
        prs[7] = pr(7, head: "fix-upload")
        let spawned = try await runner(config()).run(
            ChildSpawnRequest(
                parentSessionID: parent.id, work: .pr(url: "https://github.com/acme/widgets/pull/7#issuecomment-1")),
            appState: appState, store: store)

        let path = "\(workspaceDir)/\(ChildSpawn.prDirectory(repo: "widgets", number: 7, title: "Fix the flaky upload"))"
        #expect(spawned.result["worktree_path"] == .string(path))
        #expect(spawned.result["branch"] == .string("fix-upload"))
        #expect(spawned.result["pr_url"] == .string("https://github.com/acme/widgets/pull/7"))
        let links = appState.links[spawned.sessionID] ?? []
        let link = try #require(links.first)
        #expect(links.count == 1)
        #expect(link.linkType == .pr && link.label == "PR #7")
        #expect(link.url == "https://github.com/acme/widgets/pull/7")
        #expect(spawned.result["pr_link_id"] == .string(link.id.uuidString))
        #expect(store.data.links.contains { $0.id == link.id })
        #expect(spawned.prompt.hasPrefix("You own PR #7"))

        let upstream = try await git(["rev-parse", "--abbrev-ref", "@{upstream}"], path)
        #expect(upstream.trimmingCharacters(in: .whitespacesAndNewlines) == "origin/fix-upload")
    }

    @Test func aLocalBranchWithUnpushedCommitsIsCheckedOutAsItIsAndNeverDeleted() async throws {
        let parent = addParent()
        try await pushBranch("fix-upload")
        // A local branch one commit ahead of origin, checked out nowhere.
        let scratch = "\(root)/local-work"
        try await git(["worktree", "add", "-q", "-b", "fix-upload", scratch, "origin/fix-upload"], clone)
        try "local\n".write(toFile: "\(scratch)/local.txt", atomically: true, encoding: .utf8)
        try await git(["add", "-A"], scratch)
        try await git(["commit", "-q", "-m", "unpushed"], scratch)
        try await git(["worktree", "remove", "--force", scratch], clone)
        let tip = try await git(["rev-parse", "refs/heads/fix-upload"], clone)
        prs[7] = pr(7, head: "fix-upload")

        let runner = runner(config())
        let plan = try await runner.prepare(
            ChildSpawnRequest(parentSessionID: parent.id, work: .pr(url: "https://github.com/acme/widgets/pull/7")),
            snapshot: ChildSpawnSnapshot.read(appState, parent: parent.id))
        #expect(plan.checkout == .existingLocal)
        try keepIndexInTheSecond(of: "local.txt", hook: "post-checkout", in: clone)
        _ = try await runner.checkOut(plan)
        #expect(try await git(["rev-parse", "HEAD"], plan.worktreePath) == tip)
        #expect(try await indexSettles(plan.worktreePath, after: "local.txt"))

        // A commit that refuses takes the worktree back, and keeps the branch.
        await runner.undoCheckOut(plan)
        #expect(!FileManager.default.fileExists(atPath: plan.worktreePath))
        #expect(try await git(["rev-parse", "refs/heads/fix-upload"], clone) == tip)
    }

    @Test func aBranchInTheParentsOtherWorktreeIsTakenOver() async throws {
        let parent = addParent()
        try await pushBranch("fix-upload")
        let side = "\(workspaceDir)/widgets-side"
        try await git(["worktree", "add", "-q", side, "fix-upload"], clone)
        try "keep me\n".write(toFile: "\(side)/notes.txt", atomically: true, encoding: .utf8)
        let sideRow = SessionWorktree(
            sessionID: parent.id, repoName: "widgets", repoPath: clone, worktreePath: side, branch: "fix-upload")
        appState.worktrees[parent.id]?.append(sideRow)
        store.mutate { data in data.worktrees.append(sideRow) }
        prs[7] = pr(7, head: "fix-upload")

        let spawned = try await runner(config()).run(
            ChildSpawnRequest(parentSessionID: parent.id, work: .pr(url: "https://github.com/acme/widgets/pull/7")),
            appState: appState, store: store)

        #expect(spawned.result["took_over_worktree"] == .bool(true))
        #expect(spawned.result["worktree_path"] == .string(side))
        // The parent is told the worktree isn't its own any more.
        let warning = try #require(spawned.result["warning"]?.stringValue)
        #expect(warning.contains("Stop working there"))
        #expect(warning.contains(side) && warning.contains(parent.name))
        let moved = try #require(appState.worktrees[spawned.sessionID]?.first)
        #expect(moved.id == sideRow.id)
        #expect(moved.isPrimary)
        #expect(appState.worktrees[parent.id]?.contains { $0.id == sideRow.id } == false)
        #expect(appState.worktrees[parent.id]?.count == 1)
        let stored = try #require(store.data.worktrees.first { $0.id == sideRow.id })
        #expect(stored.sessionID == spawned.sessionID)
        // The files stay where they are.
        #expect(try String(contentsOfFile: "\(side)/notes.txt", encoding: .utf8) == "keep me\n")
        #expect(appState.links[spawned.sessionID]?.first?.linkType == .pr)
    }

    /// Completion finds a PR link by GitHub's own `url`, as an exact string,
    /// so the link stores that URL and not the case the caller typed.
    @Test func aPRURLTypedInAnotherCaseIsLinkedByGitHubsOwnURL() async throws {
        let parent = addParent()
        try await pushBranch("fix-upload")
        prs[7] = pr(7, head: "fix-upload")
        let spawned = try await runner(config()).run(
            ChildSpawnRequest(
                parentSessionID: parent.id, work: .pr(url: "https://github.com/Acme/Widgets/pull/7#issuecomment-1")),
            appState: appState, store: store)
        let link = try #require(appState.links[spawned.sessionID]?.first)
        #expect(link.url == "https://github.com/acme/widgets/pull/7")
        #expect(spawned.result["pr_url"] == .string("https://github.com/acme/widgets/pull/7"))
        #expect(spawned.prompt.contains("https://github.com/acme/widgets/pull/7"))
        #expect(!spawned.prompt.contains("Acme/Widgets"))
    }

    @Test func theStoredPRURLIsGitHubsWhenItIsTheSamePR() throws {
        let asked = try MCPSpawnURL.parse("https://github.com/acme/widgets/pull/7", expecting: .pullRequest)
        #expect(ChildSpawnRunner.storedPRURL(fetched: "https://github.com/Acme/Widgets/pull/7", asked: asked)
            == "https://github.com/Acme/Widgets/pull/7")
        // An answer that isn't the PR asked for, or doesn't parse, keeps the caller's.
        for odd in ["https://github.com/acme/widgets/pull/8", "https://github.com/other/widgets/pull/7", "", "nonsense"] {
            #expect(ChildSpawnRunner.storedPRURL(fetched: odd, asked: asked) == "https://github.com/acme/widgets/pull/7")
        }
    }

    // MARK: Names and prompt files

    @Test func aNameAnotherSessionHasIsRefusedBeforeAnythingIsCreated() async throws {
        let parent = addParent()
        for name in [parent.name, parent.name.uppercased(), "crow-1823/parent"] {
            var request = task(parent)
            request.name = name
            let refusal = await refusal(request, config: config())
            #expect(refusal?.code == "name_taken", "\(name)")
            #expect(refusal?.message.contains(parent.id.uuidString) == true)
        }
        #expect(appState.sessions.count == 1)
        let slug = ChildSpawn.taskSlug("Split the settings migration")
        #expect(!FileManager.default.fileExists(atPath: "\(workspaceDir)/widgets-\(slug)"))
    }

    @Test func aDefaultNameAnotherSessionHasStepsToTheNextSuffix() async throws {
        let parent = addParent()
        let slug = ChildSpawn.taskSlug("Split the settings migration")
        appState.sessions.append(Session(name: "widgets-\(slug)"))
        let spawned = try await runner(config()).run(task(parent), appState: appState, store: store)
        #expect(spawned.result["name"] == .string("widgets-\(slug)-2"))
    }

    @Test func aPromptFileThatCantBeWrittenIsNotReturned() async throws {
        let parent = addParent()
        let spawned = try await runner(config(), promptWriteFails: true).run(
            task(parent), appState: appState, store: store)
        #expect(spawned.result["prompt_path"] == .null)
        #expect(appState.sessions.contains { $0.id == spawned.sessionID }, "the agent gets the prompt directly")
    }

    /// The settings carry the child's session id, which its commit trailer
    /// needs. When they can't be written, the spawn is taken back whole: the
    /// session, its PR link, and the worktree the parent handed over.
    @Test func settingsThatCantBeWrittenTakeTheWholeSpawnBack() async throws {
        let parent = addParent()
        try await pushBranch("fix-upload")
        let side = "\(workspaceDir)/widgets-side"
        try await git(["worktree", "add", "-q", side, "fix-upload"], clone)
        try FileManager.default.createDirectory(atPath: "\(side)/.claude", withIntermediateDirectories: true)
        let settings = "\(side)/.claude/settings.local.json"
        try "not json\n".write(toFile: settings, atomically: true, encoding: .utf8)
        let sideRow = SessionWorktree(
            sessionID: parent.id, repoName: "widgets", repoPath: clone, worktreePath: side, branch: "fix-upload")
        appState.worktrees[parent.id]?.append(sideRow)
        store.mutate { data in data.worktrees.append(sideRow) }
        prs[7] = pr(7, head: "fix-upload")
        let request = ChildSpawnRequest(
            parentSessionID: parent.id, work: .pr(url: "https://github.com/acme/widgets/pull/7"))

        let refused = await refusal(request, config: config())
        #expect(refused?.code == "settings")
        #expect(refused?.message.contains(settings) == true)
        #expect(refused?.message.contains("nothing was created") == true)
        #expect(appState.sessions.map(\.id) == [parent.id])
        #expect(store.data.sessions.isEmpty)
        #expect(appState.links.values.flatMap { $0 }.isEmpty)
        #expect(store.data.links.isEmpty)
        let back = try #require(appState.worktrees[parent.id]?.first { $0.id == sideRow.id })
        #expect(back.sessionID == parent.id && !back.isPrimary && back.branch == "fix-upload")
        let stored = try #require(store.data.worktrees.first { $0.id == sideRow.id })
        #expect(stored.sessionID == parent.id && !stored.isPrimary)
        #expect(appState.worktrees.count == 1)
        #expect(try String(contentsOfFile: settings, encoding: .utf8) == "not json\n")

        // Fixed, the spawn goes through: nothing holds the PR.
        try FileManager.default.removeItem(atPath: settings)
        let spawned = try await runner(config()).run(request, appState: appState, store: store)
        #expect(spawned.result["took_over_worktree"] == .bool(true))
    }

    @Test func theCommitChecksTheCapAgain() async throws {
        let parent = addParent()
        let runner = runner(config(cap: 1))
        let plan = try await runner.prepare(task(parent), snapshot: ChildSpawnSnapshot.read(appState, parent: parent.id))
        // Another spawn landed first.
        appState.sessions.append(Session(name: "raced", parentSessionID: parent.id, notifyParent: true))
        #expect(throws: ChildSpawnRefusal.self) {
            _ = try ChildSpawnRunner.commit(plan, appState: self.appState, store: self.store, cap: 1)
        }
    }

    @Test func theCommitChecksTheNameAgain() async throws {
        let parent = addParent()
        let runner = runner(config())
        let plan = try await runner.prepare(task(parent), snapshot: ChildSpawnSnapshot.read(appState, parent: parent.id))
        // Another session took the name first.
        appState.sessions.append(Session(name: plan.sessionName))
        #expect(throws: ChildSpawnRefusal.self) {
            _ = try ChildSpawnRunner.commit(plan, appState: self.appState, store: self.store, cap: 5)
        }
    }
}

/// How many fetches ran, and the most that ran at once.
private final class FetchOverlap: @unchecked Sendable {
    private let lock = NSLock()
    private var now = 0
    private var startedCount = 0
    private var most = 0

    var started: Int { lock.lock(); defer { lock.unlock() }; return startedCount }
    var mostAtOnce: Int { lock.lock(); defer { lock.unlock() }; return most }

    func begin() {
        lock.lock(); defer { lock.unlock() }
        now += 1
        startedCount += 1
        most = max(most, now)
    }

    func end() {
        lock.lock(); defer { lock.unlock() }
        now -= 1
    }
}
