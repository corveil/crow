import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// crow#1823: the pure rules of `spawn-child`: the request, names, the
/// permission cap, what a child inherits, the live-children cap and who holds
/// a PR.
@Suite("Spawn child: rules (crow#1823)")
struct ChildSpawnTests {

    // MARK: Request

    @Test func aTaskNeedsARepoAndAPRNeedsNone() throws {
        let parent = UUID()
        let task = try ChildSpawn.request(from: [
            "parent_session_id": .string(parent.uuidString), "task": .string("Bump the SDK"),
            "repo": .string("crow"), "workspace": .string("Corveil"), "name": .string("sdk"),
            "base_branch": .string("release/2.4"),
        ])
        #expect(task == ChildSpawnRequest(
            parentSessionID: parent, workspace: "Corveil", work: .task(repo: "crow", text: "Bump the SDK"),
            name: "sdk", baseBranch: "release/2.4"))

        let pr = try ChildSpawn.request(from: ["pr_url": .string(" https://github.com/acme/widgets/pull/7 ")])
        #expect(pr == ChildSpawnRequest(parentSessionID: nil, work: .pr(url: "https://github.com/acme/widgets/pull/7")))
    }

    // crow#1831: `notify` defaults to true; only a boolean is taken.
    @Test func notifyDefaultsOnAndTakesABoolean() throws {
        let base: [String: JSONValue] = ["task": .string("x"), "repo": .string("crow")]
        #expect(try ChildSpawn.request(from: base).notifyParent)
        var quiet = base
        quiet["notify"] = .bool(false)
        #expect(try !ChildSpawn.request(from: quiet).notifyParent)
        quiet["notify"] = .null
        #expect(try ChildSpawn.request(from: quiet).notifyParent)
        quiet["notify"] = .string("no")
        #expect(throws: ChildSpawnRefusal.self) { _ = try ChildSpawn.request(from: quiet) }
    }

    // Review of #1906: `--with-children` reaches spawn-child children only.
    @Test func onlySpawnChildChildrenAreReachedWithTheParent() {
        let parent = UUID()
        let spawned = Session(name: "a", parentSessionID: parent, notifyParent: true)
        let quiet = Session(name: "b", parentSessionID: parent, notifyParent: false)
        let lineage = Session(name: "c", parentSessionID: parent)
        let archived = Session(name: "d", status: .archived, parentSessionID: parent, notifyParent: true)
        let all = [spawned, quiet, lineage, archived]
        #expect(spawned.isSpawnedChild && quiet.isSpawnedChild && !lineage.isSpawnedChild)
        #expect(ChildSpawn.spawnedLiveChildren(of: parent, in: all).map(\.id) == [spawned.id, quiet.id])
        #expect(ChildSpawn.liveChildren(of: parent, in: all).count == 3, "the spawn cap still counts every live child")
    }

    @Test func withChildrenAndTheArchiveQuestion() throws {
        #expect(try !ChildSpawn.withChildren([:]))
        #expect(try ChildSpawn.withChildren(["with_children": .bool(true)]))
        #expect(throws: ChildSpawnRefusal.self) { _ = try ChildSpawn.withChildren(["with_children": .int(1)]) }
        let parent = Session(name: "api-work")
        let one = [Session(name: "api-retry-backoff", parentSessionID: parent.id)]
        let two = one + [Session(name: "infra-terraform", parentSessionID: parent.id)]
        #expect(ChildSpawn.archiveWarning(parent: parent, children: one).contains("its 1 child still runs"))
        let warning = ChildSpawn.archiveWarning(parent: parent, children: two)
        #expect(warning.contains("its 2 children still run: api-retry-backoff ("))
        #expect(warning.hasSuffix("crow set-status --session \(parent.id.uuidString) archived --with-children"))
    }

    @Test(arguments: [
        (["task": JSONValue.string("x")], "task needs repo"),
        (["pr_url": .string("https://github.com/a/b/pull/1"), "repo": .string("b")], "repo goes with task"),
        ([:], "Pass task (with repo)"),
        (["task": .string("x"), "repo": .string("b"), "pr_url": .string("https://github.com/a/b/pull/1")], "not both"),
        (["task": .string("x"), "repo": .string("b"), "parent_session_id": .string("nope")], "must be a session UUID"),
        (["task": .int(3), "repo": .string("b")], "task must be a string"),
    ])
    func aMalformedRequestIsRefused(params: [String: JSONValue], says: String) {
        #expect {
            _ = try ChildSpawn.request(from: params)
        } throws: { error in
            guard let refusal = error as? ChildSpawnRefusal else { return false }
            return refusal.code == "bad_request" && refusal.message.contains(says)
        }
    }

    @Test func theFlagOffRefusalNamesTheFlag() {
        #expect(ChildSpawnRefusal.flagOff.code == "flag_off")
        #expect(ChildSpawnRefusal.flagOff.message.contains("threads.children"))
        #expect(ChildSpawnRefusal.flagOff.message.contains("crow flag on threads.children"))
    }

    @Test func theFlagIsRegisteredGlobalWithAnOwnerAndAMetric() {
        let spec = ExperimentSpec.threadsChildren
        #expect(spec.key == "threads.children")
        #expect(spec.scope == .global)
        #expect(!spec.owner.isEmpty)
        #expect(spec.metric.contains("target 0"))
        #expect(ExperimentRegistry.all.contains { $0.key == spec.key })
    }

    // MARK: Names

    @Test func aTaskIsNamedLikeATicketlessWorktree() {
        let slug = ChildSpawn.taskSlug("Split the settings migration into its own PR")
        #expect(!slug.isEmpty)
        let names = ChildSpawn.taskNames(repo: "Crow", slug: slug)
        #expect(names.directory == "crow-\(slug)")
        #expect(names.branch == "feature/\(slug)")
        #expect(ChildSpawn.suffixed(slug, 1) == slug)
        #expect(ChildSpawn.suffixed(slug, 2) == "\(slug)-2")
        #expect(ChildSpawn.suffixed(slug, 3) == "\(slug)-3")
        #expect(ChildSpawn.taskSlug("!!! ???") == "task")
        // An MCP caller's marker doesn't name the branch.
        #expect(ChildSpawn.taskSlug("[via MCP: Claude 1a2b3c4d] Bump the SDK") == ChildSpawn.taskSlug("Bump the SDK"))
        #expect(ChildSpawn.taskSlug("[via MCP: stdio] Bump the SDK") == ChildSpawn.taskSlug("Bump the SDK"))
    }

    @Test func aPRFolderCarriesItsNumberAndTitle() {
        #expect(ChildSpawn.prDirectory(repo: "widgets", number: 7, title: "Fix flaky upload test")
            == "widgets-pr-7-\(StartWork.slug(fromTitle: "Fix flaky upload test"))")
        #expect(ChildSpawn.prDirectory(repo: "widgets", number: 7, title: "!!!") == "widgets-pr-7")
    }

    @Test func aPromptFileNameHoldsNoSlash() {
        #expect(ChildSpawnRunner.fileSafe("crow-pr-7-fix") == "crow-pr-7-fix")
        #expect(ChildSpawnRunner.fileSafe("../../etc/x") == "..-..-etc-x")
        #expect(!ChildSpawnRunner.fileSafe("a/b c").contains("/"))
    }

    // MARK: Permission mode, model and effort

    private func session(
        _ name: String, kind: SessionKind = .work, agent: AgentKind = .claudeCode, mode: String? = nil,
        model: String? = nil, effort: String? = nil, parent: UUID? = nil, status: SessionStatus = .active,
        createdAt: Date = Date()
    ) -> Session {
        Session(
            name: name, status: status, kind: kind, agentKind: agent, agentPermissionMode: mode, agentModel: model,
            agentEffort: effort, createdAt: createdAt, parentSessionID: parent)
    }

    @Test func aChildNeverStartsInAutoUnlessItsParentIsInAuto() {
        var config = AppConfig()
        config.coderViewAutoPermissionMode = false
        #expect(ChildSpawn.permissionMode(parent: session("p", mode: "auto"), config: config) == "plan")

        config.coderViewAutoPermissionMode = true
        #expect(ChildSpawn.permissionMode(parent: session("p", mode: "auto"), config: config) == "auto")
        #expect(ChildSpawn.permissionMode(parent: session("p", mode: "plan"), config: config) == "plan")
        #expect(ChildSpawn.permissionMode(parent: session("p", mode: "acceptEdits"), config: config) == "plan")
        // A terminal parent with no stored mode: the one its kind launches in.
        #expect(ChildSpawn.permissionMode(parent: session("p"), config: config) == "auto")
        config.managerAutoPermissionMode = false
        #expect(ChildSpawn.permissionMode(parent: session("m", kind: .manager), config: config) == "plan")
        // No parent: the work default.
        #expect(ChildSpawn.permissionMode(parent: nil, config: config) == "auto")
    }

    @Test func aChildTakesModelAndEffortOnlyFromAClaudeCodeParent() {
        let claude = session("p", model: "claude-opus-5-5", effort: "high")
        #expect(ChildSpawn.inheritedOptions(parent: claude) == ("claude-opus-5-5", "high"))
        let codex = session("p", agent: .codex, model: "gpt-x", effort: "high")
        #expect(ChildSpawn.inheritedOptions(parent: codex) == (nil, nil))
        #expect(ChildSpawn.inheritedOptions(parent: nil) == (nil, nil))
        // A Claude Code parent whose model was chosen for Codex before a
        // handoff passes none on (crow#1872 review).
        var handedOff = session("p", agent: .codex)
        handedOff.chooseAgentOptions(model: "gpt-5.5", effort: "minimal")
        handedOff.applyAgentKind(.claudeCode)
        #expect(ChildSpawn.inheritedOptions(parent: handedOff) == (nil, nil))
    }

    // MARK: Cap

    @Test func theSixthLiveChildIsRefusedListingTheLiveOnes() throws {
        let parent = session("parent")
        let old = Date(timeIntervalSince1970: 1_000)
        var sessions = [parent]
        for i in 0..<5 {
            sessions.append(session("child-\(i)", parent: parent.id, createdAt: old.addingTimeInterval(Double(i))))
        }
        sessions.append(session("done", parent: parent.id, status: .completed))
        sessions.append(session("gone", parent: parent.id, status: .archived))
        sessions.append(session("someone else's", parent: UUID()))

        #expect(ChildSpawn.liveChildren(of: parent.id, in: sessions).map(\.name)
            == ["child-0", "child-1", "child-2", "child-3", "child-4"])
        let refusal = try #require(ChildSpawn.capRefusal(parent: parent, sessions: sessions, cap: 5))
        #expect(refusal.code == "child_cap")
        for i in 0..<5 { #expect(refusal.message.contains("child-\(i)")) }
        #expect(!refusal.message.contains("done"))
        #expect(refusal.message.contains("--max-live-children"))
        #expect(ChildSpawn.capRefusal(parent: parent, sessions: sessions, cap: 6) == nil)
    }

    // MARK: Held PRs

    @Test func aPRIsHeldOnlyByALiveSessionsOwnPRLink() {
        let holder = session("holder")
        let done = session("done", status: .completed)
        let secondary = session("secondary")
        let custom = session("custom")
        let links: [UUID: [SessionLink]] = [
            holder.id: [SessionLink(
                sessionID: holder.id, label: "PR #7", url: "https://github.com/Acme/Widgets/pull/7/files",
                linkType: .pr)],
            done.id: [SessionLink(
                sessionID: done.id, label: "PR #8", url: "https://github.com/acme/widgets/pull/8", linkType: .pr)],
            custom.id: [SessionLink(
                sessionID: custom.id, label: "PR #9", url: "https://github.com/acme/widgets/pull/9",
                linkType: .custom)],
        ]
        let sessions = [holder, done, secondary, custom]
        #expect(ChildSpawn.prKey("https://github.com/acme/widgets/pull/7#discussion") == "acme/widgets#7")
        #expect(ChildSpawn.holder(ofPR: "acme/widgets#7", sessions: sessions, links: links)?.id == holder.id)
        #expect(ChildSpawn.holder(ofPR: "acme/widgets#8", sessions: sessions, links: links) == nil)
        #expect(ChildSpawn.holder(ofPR: "acme/widgets#9", sessions: sessions, links: links) == nil)
    }

    // MARK: First message

    @Test func bothFirstMessagesCarryTheOnePRRule() {
        let task = ChildSpawn.taskPrompt(
            task: "Bump the SDK", parentName: "crow-1823", repo: "crow", worktreePath: "/dev/ws/crow-bump",
            branch: "feature/bump", base: "main", canSpawnChildren: true)
        #expect(task.hasPrefix("Bump the SDK"))
        #expect(task.contains("crow-1823"))
        let pr = ChildSpawn.prPrompt(
            number: 7, title: "Fix it", url: "https://github.com/acme/widgets/pull/7", branch: "fix-it",
            parentName: nil, repo: "widgets", worktreePath: "/dev/ws/widgets-pr-7-fix", canSpawnChildren: true)
        #expect(pr.hasPrefix("You own PR #7"))
        #expect(pr.contains("Keep it green and answer its reviews"))
        for prompt in [task, pr] {
            #expect(prompt.contains("One session, one PR."))
            #expect(prompt.contains("crow spawn-child --repo <repo>"))
        }
    }

    /// Without `threads.children` a spawn with a parent is refused, so a
    /// session let through on `threads.quickSpawn` alone (crow#1834) is never
    /// told to start a child, or to turn a flag on for one.
    @Test func withoutChildrenTheOnePRRuleHandsTheSecondPRToAPerson() {
        let rule = ChildSpawn.onePRRule(repo: "widgets", canSpawnChildren: false)
        #expect(rule.hasPrefix("One session, one PR."))
        #expect(rule.contains("don't open it here. Don't start another session or turn on a trial flag"))
        #expect(rule.contains("say in your final message what the other change is and why"))
        #expect(!rule.contains("spawn-child"))
        #expect(!rule.contains("crow flag on"))
        let task = ChildSpawn.taskPrompt(
            task: "Bump the SDK", parentName: nil, repo: "widgets", worktreePath: "/dev/ws/widgets-bump",
            branch: "feature/bump", base: "main", canSpawnChildren: false)
        let pr = ChildSpawn.prPrompt(
            number: 7, title: "Fix it", url: "https://github.com/acme/widgets/pull/7", branch: "fix-it",
            parentName: nil, repo: "widgets", worktreePath: "/dev/ws/widgets-pr-7-fix", canSpawnChildren: false)
        for prompt in [task, pr] {
            #expect(prompt.hasSuffix(rule))
            #expect(!prompt.contains("crow spawn-child --"))
        }
    }

    /// ADR 0039 rule 5: a ticketless PR's body gives its brief and how the
    /// change was verified. The task child writes that body; a PR child's PR
    /// already has one.
    @Test func aTaskChildIsToldItsPRBodyMustCarryTheBriefAndTheVerification() {
        let task = ChildSpawn.taskPrompt(
            task: "Bump the SDK", parentName: nil, repo: "crow", worktreePath: "/dev/ws/crow-bump",
            branch: "feature/bump", base: "main", canSpawnChildren: true)
        #expect(task.contains(ChildSpawn.prBodyRule))
        #expect(task.contains("give the brief above"))
        #expect(task.contains("how you verified the change"))
        #expect(task.contains("not with `gh pr create --fill`"))
        // The rule comes after the brief, so the brief is still the message's start.
        #expect(task.hasPrefix("Bump the SDK"))
    }

    // MARK: Worktree lists

    @Test func aPorcelainWorktreeListGivesPathsAndShortBranches() {
        let text = """
            worktree /dev/ws/crow
            HEAD 1111111111111111111111111111111111111111
            branch refs/heads/main

            worktree /dev/ws/crow-pr-7-fix
            HEAD 2222222222222222222222222222222222222222
            branch refs/heads/fix/it

            worktree /dev/ws/crow-detached
            HEAD 3333333333333333333333333333333333333333
            detached

            """
        #expect(ChildSpawn.parseWorktreeList(text) == [
            .init(path: "/dev/ws/crow", branch: "main"),
            .init(path: "/dev/ws/crow-pr-7-fix", branch: "fix/it"),
            .init(path: "/dev/ws/crow-detached", branch: nil),
        ])
    }
}
