import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
import Foundation

/// A pull request as `spawn-child` reads it.
public struct ChildSpawnPR: Equatable, Sendable {
    public var number: Int
    /// `OPEN`, `CLOSED` or `MERGED`.
    public var state: String
    public var title: String
    public var headRefName: String
    /// From a fork: its head isn't on `origin`.
    public var isCrossRepository: Bool
    public var url: String

    public init(number: Int, state: String, title: String, headRefName: String, isCrossRepository: Bool, url: String) {
        self.number = number
        self.state = state
        self.title = title
        self.headRefName = headRefName
        self.isCrossRepository = isCrossRepository
        self.url = url
    }
}

/// Everything `spawn-child` reads or runs outside crowd, injected so tests
/// use fixtures and real repos in temp folders, never live data (ADR 0012).
public struct ChildSpawnIO: Sendable {
    /// `git <args>` in `cwd`; stdout on success.
    public var git: WorktreeSessionSettings.Git
    /// A GitHub pull request, by `owner/repo` and number.
    public var fetchPR: @Sendable (_ repoSlug: String, _ number: Int) async -> Result<ChildSpawnPR, StartWorkIOError>
    /// The clones a workspace folder leads to (``StartWorkCloneScan/scan(_:)``).
    public var listClones: @Sendable (_ workspaceDir: String) -> [StartWorkClone]
    public var fileExists: @Sendable (_ path: String) -> Bool
    /// Write a file, creating its folder.
    public var writeFile: @Sendable (_ path: String, _ contents: String) throws -> Void

    public init(
        git: @escaping WorktreeSessionSettings.Git,
        fetchPR: @escaping @Sendable (String, Int) async -> Result<ChildSpawnPR, StartWorkIOError>,
        listClones: @escaping @Sendable (String) -> [StartWorkClone],
        fileExists: @escaping @Sendable (String) -> Bool,
        writeFile: @escaping @Sendable (String, String) throws -> Void
    ) {
        self.git = git
        self.fetchPR = fetchPR
        self.listClones = listClones
        self.fileExists = fileExists
        self.writeFile = writeFile
    }

    /// The real IO: `git` and `gh` (direct argv), and the workspace folders.
    public static func live() -> ChildSpawnIO {
        ChildSpawnIO(
            // No terminal prompts, as SharedJobStore's git. A fetch is killed,
            // with the `ssh` it started, when its task is cancelled:
            // ChildSpawnFetchGate cancels one that runs past its limit.
            git: { args, cwd in
                await StartWorkProcess.output(
                    ["git"] + args, env: ["GIT_TERMINAL_PROMPT": "0"], cwd: cwd, killOnCancel: args.first == "fetch")
            },
            fetchPR: { slug, number in
                let result = await StartWorkProcess.output(
                    ["gh", "pr", "view", String(number), "--repo", slug, "--json",
                     "number,state,title,headRefName,isCrossRepository,url"],
                    cwd: NSTemporaryDirectory())
                switch result {
                case .failure(let error): return .failure(error)
                case .success(let text): return ChildSpawnIO.parsePR(text)
                }
            },
            listClones: { StartWorkCloneScan.scan($0) },
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            writeFile: { path, contents in
                try FileManager.default.createDirectory(
                    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try contents.write(toFile: path, atomically: true, encoding: .utf8)
            })
    }

    /// `gh pr view --json number,state,title,headRefName,isCrossRepository,url`.
    static func parsePR(_ text: String) -> Result<ChildSpawnPR, StartWorkIOError> {
        guard let json = StartWork.jsonObject(text), let number = json["number"] as? Int,
              let head = json["headRefName"] as? String, let url = json["url"] as? String else {
            return .failure(StartWorkIOError("unreadable gh pr view response"))
        }
        return .success(ChildSpawnPR(
            number: number, state: (json["state"] as? String ?? "").uppercased(),
            title: json["title"] as? String ?? "PR #\(number)", headRefName: head,
            isCrossRepository: json["isCrossRepository"] as? Bool ?? false, url: url))
    }
}

/// What `spawn-child` reads from `AppState` before it does anything, taken on
/// the main actor in one go.
public struct ChildSpawnSnapshot: Sendable {
    public var sessions: [Session]
    public var links: [UUID: [SessionLink]]
    /// The parent's worktrees; empty without a parent.
    public var parentWorktrees: [SessionWorktree]

    public init(sessions: [Session], links: [UUID: [SessionLink]], parentWorktrees: [SessionWorktree]) {
        self.sessions = sessions
        self.links = links
        self.parentWorktrees = parentWorktrees
    }

    @MainActor
    public static func read(_ appState: AppState, parent: UUID?) -> ChildSpawnSnapshot {
        ChildSpawnSnapshot(
            sessions: appState.sessions, links: appState.links,
            parentWorktrees: parent.map { appState.worktrees(for: $0) } ?? [])
    }
}

/// Everything the spawn needs, worked out before anything is created.
public struct ChildSpawnPlan: Sendable {
    /// How the child's worktree comes to be.
    public enum Checkout: Equatable, Sendable {
        /// `worktree add -b <branch> --no-track origin/<base>`: a task.
        case newBranch(base: String)
        /// `worktree add -b <branch> --track origin/<branch>`: a PR with no
        /// local branch yet.
        case trackRemote
        /// `worktree add <path> <branch>`: a PR whose local branch exists and
        /// isn't checked out anywhere. Its commits stay as they are.
        case existingLocal
        /// The parent's worktree (this row) already has the PR's branch: the
        /// row moves to the child and the files stay.
        case takeover(worktreeID: UUID)
    }

    public var parent: Session?
    public var workspace: WorkspaceInfo
    /// The clone's folder name, stored as the worktree's `repoName`.
    public var repoName: String
    public var repoPath: String
    public var worktreePath: String
    public var branch: String
    public var slug: String
    public var sessionName: String
    public var checkout: Checkout
    public var pr: ChildSpawnPR?
    public var prompt: String
    /// Claude Code, or Codex when the request asks for it (crow#1988).
    public var agent: AgentKind = .claudeCode
    public var permissionMode: String
    public var model: String?
    public var effort: String?
    /// Whether the parent gets child notices from it (crow#1831). Only a
    /// child with a parent records it.
    public var notifyParent: Bool = true
}

/// What the commit created.
public struct ChildSpawnCommit: Sendable {
    public var session: Session
    public var worktree: SessionWorktree
    public var prLink: SessionLink?
    /// A takeover's worktree row as the parent held it, so a spawn that
    /// fails after the commit can give it back.
    public var takenFrom: SessionWorktree?
}

/// Runs a `spawn-child` (crow#1823): checks every refusal before anything is
/// created, makes the worktree, creates the session and its rows, and writes
/// what `/crow-workspace` writes into a worktree. Starting the agent is the
/// RPC's: it lives with the SDK runtime in crowd.
///
/// It never deletes a branch. A PR's local branch that exists and isn't
/// checked out anywhere is checked out as it is, and a task's branch name
/// steps to `-2`, `-3` while a local or remote branch of that name exists,
/// so `GitManager`'s delete-and-retry never runs here.
public struct ChildSpawnRunner: Sendable {
    public let devRoot: String
    public let config: AppConfig
    public let io: ChildSpawnIO
    let claims: StartWorkClaims
    /// Fetches in one clone, one at a time (crow#1834).
    let fetchGate: ChildSpawnFetchGate
    /// This host's SDK runtime check, asked only for an agent it decides
    /// (crow#1988: Codex).
    let sdkHost: @Sendable () async -> AgentRuntimeStatus?

    public init(
        devRoot: String, config: AppConfig, io: ChildSpawnIO, claims: StartWorkClaims = .shared,
        fetchGate: ChildSpawnFetchGate = .shared,
        sdkHost: @escaping @Sendable () async -> AgentRuntimeStatus? = { nil }
    ) {
        self.devRoot = devRoot.hasSuffix("/") ? String(devRoot.dropLast()) : devRoot
        self.config = config
        self.io = io
        self.claims = claims
        self.fetchGate = fetchGate
        self.sdkHost = sdkHost
    }

    // MARK: Run

    /// The whole spawn but the agent: plan, check out, commit, settings and
    /// the prompt file. Returns the RPC's result body (without the agent's
    /// fields), and the prompt the agent's first message is.
    @MainActor
    public func run(
        _ request: ChildSpawnRequest, appState: AppState, store: JSONStore
    ) async throws -> (result: [String: JSONValue], sessionID: UUID, prompt: String) {
        let snapshot = ChildSpawnSnapshot.read(appState, parent: request.parentSessionID)
        var plan = try await prepare(request, snapshot: snapshot)
        plan.notifyParent = request.notifyParent
        defer { claims.release(plan.worktreePath) }
        let warning = try await checkOut(plan)
        let committed: ChildSpawnCommit
        do {
            committed = try Self.commit(
                plan, appState: appState, store: store, cap: config.defaults.maxLiveChildren)
        } catch {
            await undoCheckOut(plan)
            throw error
        }
        let promptPath: String?
        do {
            promptPath = try await finish(plan, session: committed.session)
        } catch {
            // The worktree's settings weren't written, so the child would
            // commit without its session trailer. Take everything back, so a
            // refusal still means nothing was created and a second spawn works.
            Self.uncommit(committed, appState: appState, store: store)
            await undoCheckOut(plan)
            throw error
        }
        var result = Self.resultJSON(plan, committed: committed, promptPath: promptPath)
        if let warning { Self.addWarning(warning, to: &result) }
        if case .takeover = plan.checkout, let parent = plan.parent {
            Self.addWarning(
                "Session \(parent.name) handed its worktree \(plan.worktreePath) and branch \(plan.branch) to "
                    + "\(committed.session.name), which owns them from now on. Stop working there: don't "
                    + "edit, commit or push in that worktree from \(parent.name).",
                to: &result)
        }
        return (result, committed.session.id, plan.prompt)
    }

    /// Why a PR whose branch is checked out in the parent's primary worktree
    /// can't go to a child, and how to clear it. A child can't take the
    /// worktree its parent's agent runs in. When the parent holds no PR, this
    /// branch is most likely its own PR's, which Crow links to it by branch.
    /// When it already holds another PR (crow#1833), this is a second PR
    /// opened on a new branch in that worktree: switching the worktree back
    /// to the parent's own branch frees this one, and the child then gets a
    /// worktree of its own on it.
    static func parentPrimaryMessage(
        pr: ChildSpawnPR, worktree: SessionWorktree, parent: Session?, links: [UUID: [SessionLink]], prKey: String
    ) -> String {
        let ownPR = parent.flatMap { parent in
            (links[parent.id] ?? []).first {
                $0.linkType == .pr && !$0.isSecondary && ChildSpawn.prKey($0.url) != nil
                    && ChildSpawn.prKey($0.url) != prKey
            }
        }
        guard let ownPR else {
            return "PR #\(pr.number)'s branch \(pr.headRefName) is checked out in \(worktree.worktreePath), the parent "
                + "session's primary worktree, where its own agent works: it is the parent's own PR. Crow "
                + "links it to the parent by its branch. To hand it to a child, move the parent's work to "
                + "another branch first."
        }
        let name = parent?.name ?? "the parent session"
        let ownBranch = worktree.branch.isEmpty || worktree.branch == pr.headRefName ? nil : worktree.branch
        let switchBack = ownBranch.map { "`git -C \(shellWord(worktree.worktreePath)) switch \(shellWord($0))`" }
            ?? "switch it back to the branch of its own PR"
        return "PR #\(pr.number)'s branch \(pr.headRefName) is checked out in \(worktree.worktreePath), the primary "
            + "worktree of \(name), whose own PR is \(ownPR.url). A child can't take the worktree its parent's agent "
            + "works in. Switch that worktree back to the parent's own branch (\(switchBack)), then spawn again: "
            + "the child gets a worktree of its own on \(pr.headRefName)."
    }

    /// `word` as one word of a command to paste into a shell: as it is when
    /// no shell treats any of its characters specially, single-quoted
    /// otherwise, so a path with a space still works.
    static func shellWord(_ word: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+@%:,=")
        guard !word.isEmpty, word.unicodeScalars.allSatisfy(plain.contains) else {
            return ShellLaunchArgs.shellQuote(word)
        }
        return word
    }

    /// Add a sentence to the answer's `warning`, after any already there.
    public static func addWarning(_ text: String, to result: inout [String: JSONValue]) {
        if let existing = result["warning"]?.stringValue, !existing.isEmpty {
            result["warning"] = .string(existing + " " + text)
        } else {
            result["warning"] = .string(text)
        }
    }

    // MARK: Plan

    public func prepare(_ request: ChildSpawnRequest, snapshot: ChildSpawnSnapshot) async throws -> ChildSpawnPlan {
        var parent: Session?
        if let id = request.parentSessionID {
            guard let found = snapshot.sessions.first(where: { $0.id == id }) else {
                throw ChildSpawnRefusal(
                    "parent_not_found",
                    "No session \(id.uuidString) to be the parent. Pass the spawning session's id with --parent "
                        + "(crow spawn-child uses $CROW_SESSION_ID by default).")
            }
            parent = found
        }
        if let name = request.name, !Validation.isValidSessionName(name) {
            throw ChildSpawnRefusal(
                "bad_request",
                "Invalid name (max \(Validation.maxSessionNameLength) characters, no control characters).")
        }
        if let name = request.name, let holder = Self.nameClash(name, sessions: snapshot.sessions) {
            throw Self.nameTaken(name, by: holder)
        }
        guard config.sdkRuntime.runtime(for: .work) == .sdk else {
            throw ChildSpawnRefusal(
                "sdk_runtime_off",
                "A session without a ticket runs its agent on the SDK runtime, which is off for work sessions "
                    + "(sdkRuntime.enabled and sdkRuntime.byKind.work). Turn it on with: "
                    + "crow agents set --sdk-runtime true --work-runtime sdk")
        }
        try await checkChoice(request.choice)
        if let parent, let refusal = ChildSpawn.capRefusal(
            parent: parent, sessions: snapshot.sessions, cap: config.defaults.maxLiveChildren) {
            throw refusal
        }

        switch request.work {
        case .task(let repo, let text):
            return try await prepareTask(
                request, repo: repo, text: text, parent: parent, snapshot: snapshot)
        case .pr(let url):
            if request.baseBranch != nil {
                throw ChildSpawnRefusal(
                    "bad_request", "base_branch applies to a task only: a PR's child checks out the PR's own branch.")
            }
            return try await preparePR(request, url: url, parent: parent, snapshot: snapshot)
        }
    }

    /// The agent asked for must be one the SDK runtime runs, and one this host
    /// can start there (crow#1872: Codex); its model, effort and mode, ones it
    /// takes (crow#1988).
    private func checkChoice(_ choice: AgentStartChoice) async throws {
        let agent = choice.agent ?? .claudeCode
        do {
            let host = SDKRuntimeSettings.needsHostCheck(agent: agent) ? await sdkHost() : nil
            _ = try config.sdkRuntime.newSessionRuntime(requested: .sdk, kind: .work, agent: agent, host: host)
            try choice.check(agent: agent, runtime: .sdk)
        } catch {
            throw ChildSpawnRefusal("agent", error.localizedDescription)
        }
    }

    /// The workspace's gateway must be one the agent can go through (crow#2044):
    /// refused here, before the child has a worktree.
    private func checkRoute(_ choice: AgentStartChoice, workspace: WorkspaceInfo) throws {
        guard let why = AgentRuntimeEnvironment.noRouteRefusal(
            for: workspace.gateway, agent: choice.agent ?? .claudeCode) else { return }
        throw ChildSpawnRefusal("agent", why)
    }

    /// The workspace: the one named, else the parent's (its worktree's
    /// folder, or an extra Manager's tag), else for a PR the first workspace
    /// tracking its repo.
    func resolveWorkspace(
        _ request: ChildSpawnRequest, parent: Session?, snapshot: ChildSpawnSnapshot, prRepo: String? = nil
    ) throws -> WorkspaceInfo {
        if let ref = request.workspace?.trimmingCharacters(in: .whitespaces), !ref.isEmpty {
            if let id = UUID(uuidString: ref), let match = config.workspaces.first(where: { $0.id == id }) {
                return match
            }
            let matches = config.workspaces.filter { $0.name.lowercased() == ref.lowercased() }
            guard matches.count == 1 else {
                throw ChildSpawnRefusal(
                    "workspace",
                    matches.isEmpty
                        ? "No workspace named \(ref). Configured: \(workspaceList())."
                        : "\(ref) matches \(matches.count) workspaces; pass its id.")
            }
            return matches[0]
        }
        if let parent {
            if let tag = parent.managerWorkspaceTag, let match = config.workspaces.first(where: { $0.id == tag }) {
                return match
            }
            let worktree = snapshot.parentWorktrees.first(where: \.isPrimary) ?? snapshot.parentWorktrees.first
            if let worktree,
               let name = SessionService.workspaceName(forWorktreePath: worktree.worktreePath, devRoot: devRoot),
               let match = config.workspaces.first(where: { $0.name.lowercased() == name.lowercased() }) {
                return match
            }
        }
        if let prRepo, let match = config.workspace(forRepoSlug: prRepo) { return match }
        throw ChildSpawnRefusal(
            "workspace",
            (parent.map { "Session \($0.name) has no workspace a child can inherit" } ?? "There is no parent")
                + ": name one with --workspace. Configured: \(workspaceList()).")
    }

    private func workspaceList() -> String {
        let names = config.workspaces.map(\.name)
        return names.isEmpty ? "(none)" : names.joined(separator: ", ")
    }

    private func workspaceDir(_ workspace: WorkspaceInfo) -> String { "\(devRoot)/\(workspace.name)" }

    /// Refuse a path outside `{devRoot}/{workspace}/{dir}` (CROW-1396), before
    /// anything is created, as `add-worktree` does.
    func validatePath(_ path: String) throws {
        if case .failure(let rejection) = WorktreePathPolicy.validate(
            path, devRoot: devRoot, workspaceNames: config.workspaces.map(\.name)) {
            throw ChildSpawnRefusal("path_policy", rejection.message)
        }
    }

    // MARK: Task

    private func prepareTask(
        _ request: ChildSpawnRequest, repo rawRepo: String, text: String, parent: Session?,
        snapshot: ChildSpawnSnapshot
    ) async throws -> ChildSpawnPlan {
        let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { throw ChildSpawnRefusal("bad_request", "task is empty: say what the child should do.") }
        let repoRef = rawRepo.trimmingCharacters(in: .whitespaces)
        let folder = (repoRef as NSString).lastPathComponent
        guard StartWork.isSlugPart(folder) else {
            throw ChildSpawnRefusal("bad_request", "repo must be a repository folder name such as crow, or owner/repo.")
        }
        let workspace = try resolveWorkspace(request, parent: parent, snapshot: snapshot)
        try checkRoute(request.choice, workspace: workspace)
        let lookedFor = "\(workspaceDir(workspace))/\(folder)"
        let clones = io.listClones(workspaceDir(workspace)).filter {
            if case .unreadable = $0.found { return false }
            return true
        }
        let wantSlug = repoRef.contains("/") ? repoRef.lowercased() : nil
        guard let clone = clones.first(where: { $0.name.lowercased() == folder.lowercased() })
            ?? clones.first(where: { clone in wantSlug.map { clone.remote?.slug == $0 } ?? false }) else {
            throw ChildSpawnRefusal(
                "repo_not_cloned",
                "\(repoRef) isn't cloned in workspace \(workspace.name): there is no clone at \(lookedFor). "
                    + "Clone it there first, or name the workspace that has it with --workspace.")
        }

        if case .failure(let error) = await fetchGate.fetch(["fetch", "origin"], in: clone.path, git: io.git) {
            throw ChildSpawnRefusal("git", "git fetch origin failed in \(clone.path): \(error.description)")
        }
        let base = try await baseBranch(request.baseBranch, clone: clone.path)

        // The first free slug: no folder, no local branch, no branch on origin,
        // and no other spawn setting it up right now.
        let slug = ChildSpawn.taskSlug(task)
        var chosen: (slug: String, directory: String, branch: String, path: String)?
        for attempt in 1...ChildSpawn.maxSuffix {
            let candidate = ChildSpawn.suffixed(slug, attempt)
            let names = ChildSpawn.taskNames(repo: clone.name, slug: candidate)
            let path = "\(workspaceDir(workspace))/\(names.directory)"
            if io.fileExists(path) { continue }
            if request.name == nil, Self.nameClash(names.directory, sessions: snapshot.sessions) != nil { continue }
            if await refExists("refs/heads/\(names.branch)", clone: clone.path) { continue }
            if await refExists("refs/remotes/origin/\(names.branch)", clone: clone.path) { continue }
            try validatePath(path)
            guard claims.claim(path) else { continue }
            chosen = (candidate, names.directory, names.branch, path)
            break
        }
        guard let chosen else {
            throw ChildSpawnRefusal(
                "path_exists",
                "Every name from \(slug) to \(ChildSpawn.suffixed(slug, ChildSpawn.maxSuffix)) is taken in "
                    + "\(workspaceDir(workspace)). Pass a different task, or clean up old worktrees.")
        }
        let agent = request.choice.agent ?? .claudeCode
        let options = ChildSpawn.inheritedOptions(parent: parent, agent: agent, choice: request.choice)
        return ChildSpawnPlan(
            parent: parent, workspace: workspace, repoName: clone.name, repoPath: clone.path,
            worktreePath: chosen.path, branch: chosen.branch, slug: chosen.slug,
            sessionName: request.name ?? chosen.directory, checkout: .newBranch(base: base), pr: nil,
            prompt: ChildSpawn.taskPrompt(
                task: task, parentName: parent?.name, repo: clone.name, worktreePath: chosen.path,
                branch: chosen.branch, base: base),
            agent: agent,
            permissionMode: try ChildSpawn.permissionMode(
                asked: request.choice.permissionMode, parent: parent, config: config),
            model: options.model, effort: options.effort)
    }

    /// The branch a task starts from: the one asked for (it must be on
    /// origin), else origin's HEAD, else `main` or `master` when origin has it.
    func baseBranch(_ requested: String?, clone: String) async throws -> String {
        if let requested = requested?.trimmingCharacters(in: .whitespaces), !requested.isEmpty {
            guard StartWorkRunner.isSafeRef(requested) else {
                throw ChildSpawnRefusal("bad_request", "base_branch isn't a branch name that can be used safely.")
            }
            guard await refExists("refs/remotes/origin/\(requested)", clone: clone) else {
                throw ChildSpawnRefusal("base_branch", "origin has no branch \(requested) (in \(clone)).")
            }
            return requested
        }
        if case .success(let out) = await io.git(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], clone) {
            let ref = out.trimmingCharacters(in: .whitespacesAndNewlines)
            if ref.hasPrefix("origin/") {
                let name = String(ref.dropFirst("origin/".count))
                if StartWorkRunner.isSafeRef(name) { return name }
            }
        }
        for name in ["main", "master"] where await refExists("refs/remotes/origin/\(name)", clone: clone) {
            return name
        }
        throw ChildSpawnRefusal(
            "base_branch", "Could not tell \(clone)'s default branch (no origin/HEAD, main or master): pass --base-branch.")
    }

    private func refExists(_ ref: String, clone: String) async -> Bool {
        if case .success = await io.git(["rev-parse", "--verify", "--quiet", ref], clone) { return true }
        return false
    }

    // MARK: PR

    private func preparePR(
        _ request: ChildSpawnRequest, url raw: String, parent: Session?, snapshot: ChildSpawnSnapshot
    ) async throws -> ChildSpawnPlan {
        let parsed: MCPSpawnURL
        do {
            parsed = try MCPSpawnURL.parse(raw, expecting: .pullRequest)
        } catch let error as MCPSpawnURL.Refusal {
            throw ChildSpawnRefusal("pr_url", error.message)
        }
        let workspace = try resolveWorkspace(request, parent: parent, snapshot: snapshot, prRepo: parsed.repo)
        try checkRoute(request.choice, workspace: workspace)
        let slug = parsed.repo.lowercased()
        guard let clone = io.listClones(workspaceDir(workspace)).first(where: {
            $0.remote?.host == "github.com" && $0.remote?.slug == slug
        }) else {
            throw ChildSpawnRefusal(
                "pr_repo",
                "\(parsed.repo) isn't cloned in workspace \(workspace.name) (\(workspaceDir(workspace))): a child "
                    + "starts only on a PR in a repo its workspace has. Clone it there, or name the workspace "
                    + "that has it with --workspace.")
        }

        let pr: ChildSpawnPR
        switch await io.fetchPR(parsed.repo, parsed.number) {
        case .success(let fetched): pr = fetched
        case .failure(let error):
            throw ChildSpawnRefusal("pr_fetch", "Could not read \(parsed.canonical): \(error.description)")
        }
        guard pr.state == "OPEN" else {
            throw ChildSpawnRefusal(
                "pr_not_open",
                "PR #\(pr.number) is \(pr.state.lowercased()), not open: a child looks after an open PR only.")
        }
        guard !pr.isCrossRepository else {
            throw ChildSpawnRefusal(
                "pr_fork",
                "PR #\(pr.number) comes from a fork: its branch isn't on origin, so a child can't check it out "
                    + "and push to it. Fork PRs aren't supported.")
        }
        guard StartWorkRunner.isSafeRef(pr.headRefName) else {
            throw ChildSpawnRefusal("pr_branch", "PR #\(pr.number)'s branch name can't be used safely: \(pr.headRefName.prefix(100))")
        }
        let key = "\(slug)#\(pr.number)"
        if let holder = ChildSpawn.holder(ofPR: key, sessions: snapshot.sessions, links: snapshot.links) {
            throw ChildSpawnRefusal(
                "pr_held",
                "PR #\(pr.number) is already the pr link of session \(holder.name) (\(holder.id.uuidString)), "
                    + "which watches it. A PR has one session.")
        }

        let canonical = Self.storedPRURL(fetched: pr.url, asked: parsed)
        var resolvedPR = pr
        resolvedPR.url = canonical
        let sessionName = request.name ?? ChildSpawn.prDirectory(repo: clone.name, number: pr.number, title: pr.title)
        if let holder = Self.nameClash(sessionName, sessions: snapshot.sessions) {
            throw Self.nameTaken(sessionName, by: holder)
        }
        let agent = request.choice.agent ?? .claudeCode
        let options = ChildSpawn.inheritedOptions(parent: parent, agent: agent, choice: request.choice)
        let mode = try ChildSpawn.permissionMode(
            asked: request.choice.permissionMode, parent: parent, config: config)
        func plan(path: String, checkout: ChildSpawnPlan.Checkout) -> ChildSpawnPlan {
            ChildSpawnPlan(
                parent: parent, workspace: workspace, repoName: clone.name, repoPath: clone.path,
                worktreePath: path, branch: pr.headRefName,
                slug: StartWork.slug(fromTitle: pr.title).isEmpty ? "pr-\(pr.number)" : StartWork.slug(fromTitle: pr.title),
                sessionName: sessionName, checkout: checkout, pr: resolvedPR,
                prompt: ChildSpawn.prPrompt(
                    number: pr.number, title: pr.title, url: canonical, branch: pr.headRefName,
                    parentName: parent?.name, repo: clone.name, worktreePath: path),
                agent: agent, permissionMode: mode,
                model: options.model, effort: options.effort)
        }

        // Where the branch is checked out decides everything else.
        let listed: [ChildSpawn.ListedWorktree]
        switch await io.git(["worktree", "list", "--porcelain"], clone.path) {
        case .success(let text): listed = ChildSpawn.parseWorktreeList(text)
        case .failure(let error):
            throw ChildSpawnRefusal("git", "git worktree list failed in \(clone.path): \(error.description)")
        }
        if let holderPath = listed.first(where: { $0.branch == pr.headRefName })?.path {
            guard let own = snapshot.parentWorktrees.first(where: { ChildSpawn.samePath($0.worktreePath, holderPath) })
            else {
                throw ChildSpawnRefusal(
                    "branch_checked_out",
                    "PR #\(pr.number)'s branch \(pr.headRefName) is checked out in \(holderPath), which isn't one of "
                        + "the parent's worktrees. Finish the work there, or remove that worktree, first.")
            }
            if own.isPrimary {
                throw ChildSpawnRefusal(
                    "parent_primary",
                    Self.parentPrimaryMessage(
                        pr: pr, worktree: own, parent: parent, links: snapshot.links, prKey: "\(slug)#\(pr.number)"))
            }
            guard claims.claim(own.worktreePath) else {
                throw ChildSpawnRefusal("busy", "\(own.worktreePath) is being set up by another spawn right now.")
            }
            return plan(path: own.worktreePath, checkout: .takeover(worktreeID: own.id))
        }

        let path = "\(workspaceDir(workspace))/\(ChildSpawn.prDirectory(repo: clone.name, number: pr.number, title: pr.title))"
        try validatePath(path)
        if io.fileExists(path) {
            throw ChildSpawnRefusal(
                "path_exists",
                "\(path) already exists and isn't a worktree on \(pr.headRefName). Move or remove it first.")
        }
        guard claims.claim(path) else {
            throw ChildSpawnRefusal("busy", "\(path) is being set up by another spawn right now.")
        }
        var keepClaim = false
        defer { if !keepClaim { claims.release(path) } }
        if case .failure(let error) = await fetchGate.fetch(
            ["fetch", "origin", pr.headRefName], in: clone.path, git: io.git) {
            throw ChildSpawnRefusal(
                "git", "git fetch origin \(pr.headRefName) failed in \(clone.path): \(error.description)")
        }
        let checkout: ChildSpawnPlan.Checkout =
            await refExists("refs/heads/\(pr.headRefName)", clone: clone.path) ? .existingLocal : .trackRemote
        keepClaim = true
        return plan(path: path, checkout: checkout)
    }

    // MARK: Check out

    /// Make the worktree (nothing for a takeover). Returns a warning when the
    /// repo tracks `.claude/settings.local.json` (CROW-1785).
    func checkOut(_ plan: ChildSpawnPlan) async throws -> String? {
        let args: [String]
        switch plan.checkout {
        case .takeover:
            return nil
        case .newBranch(let base):
            args = ["worktree", "add", plan.worktreePath, "-b", plan.branch, "--no-track", "origin/\(base)"]
        case .trackRemote:
            args = ["worktree", "add", plan.worktreePath, "-b", plan.branch, "--track", "origin/\(plan.branch)"]
        case .existingLocal:
            args = ["worktree", "add", plan.worktreePath, plan.branch]
        }
        if case .failure(let error) = await io.git(args, plan.repoPath) {
            throw ChildSpawnRefusal("git", "git worktree add failed in \(plan.repoPath): \(error.description)")
        }
        FreshGitIndex.settleSoon(checkout: plan.worktreePath)
        let tracked = TrackedLocalSettings.protect(worktreePath: plan.worktreePath)
        return TrackedLocalSettings.warning(for: tracked)
    }

    /// Take back a worktree ``checkOut(_:)`` made, when the commit refused.
    /// The branch goes too only when this spawn made it: a new task branch,
    /// or a PR branch that only tracks origin. An existing local branch stays.
    func undoCheckOut(_ plan: ChildSpawnPlan) async {
        switch plan.checkout {
        case .takeover: return
        case .newBranch, .trackRemote, .existingLocal: break
        }
        _ = await io.git(["worktree", "remove", "--force", plan.worktreePath], plan.repoPath)
        switch plan.checkout {
        case .newBranch, .trackRemote: _ = await io.git(["branch", "-D", plan.branch], plan.repoPath)
        case .existingLocal, .takeover: break
        }
    }

    // MARK: Commit

    /// Create the session, its worktree row (or move the parent's) and its PR
    /// link, in `appState` and the shared store at once. The cap and the PR's
    /// holder are checked again here, on the main actor, so a spawn that raced
    /// this one can't push a parent past its cap or give one PR two sessions.
    @MainActor
    public static func commit(
        _ plan: ChildSpawnPlan, appState: AppState, store: JSONStore, cap: Int
    ) throws -> ChildSpawnCommit {
        if let parentID = plan.parent?.id {
            guard let parent = appState.sessions.first(where: { $0.id == parentID }) else {
                throw ChildSpawnRefusal("parent_not_found", "The parent session \(parentID.uuidString) is gone.")
            }
            if let refusal = ChildSpawn.capRefusal(parent: parent, sessions: appState.sessions, cap: cap) {
                throw refusal
            }
        }
        if let holder = nameClash(plan.sessionName, sessions: appState.sessions) {
            throw nameTaken(plan.sessionName, by: holder)
        }
        if let pr = plan.pr, let key = ChildSpawn.prKey(pr.url),
           let holder = ChildSpawn.holder(ofPR: key, sessions: appState.sessions, links: appState.links) {
            throw ChildSpawnRefusal(
                "pr_held", "PR #\(pr.number) is already the pr link of session \(holder.name) (\(holder.id.uuidString)).")
        }
        var moved: SessionWorktree?
        if case .takeover(let id) = plan.checkout {
            guard let parentID = plan.parent?.id,
                  let row = appState.worktrees(for: parentID).first(where: { $0.id == id }) else {
                throw ChildSpawnRefusal("busy", "The parent's worktree at \(plan.worktreePath) changed while spawning.")
            }
            moved = row
        }

        var session = Session(
            name: plan.sessionName, kind: .work, agentKind: plan.agent, agentRuntime: .sdk,
            agentPermissionMode: plan.permissionMode,
            parentSessionID: plan.parent?.id, notifyParent: plan.parent == nil ? nil : plan.notifyParent)
        if plan.model != nil || plan.effort != nil {
            session.chooseAgentOptions(model: plan.model, effort: plan.effort)
        }
        let worktree: SessionWorktree
        if var row = moved, let parentID = plan.parent?.id {
            appState.worktrees[parentID]?.removeAll { $0.id == row.id }
            row.sessionID = session.id
            row.isPrimary = true
            row.branch = plan.branch
            worktree = row
        } else {
            worktree = SessionWorktree(
                sessionID: session.id, repoName: plan.repoName, repoPath: plan.repoPath,
                worktreePath: plan.worktreePath, branch: plan.branch, isPrimary: true)
        }
        let link = plan.pr.map {
            SessionLink(sessionID: session.id, label: "PR #\($0.number)", url: $0.url, linkType: .pr)
        }
        appState.sessions.append(session)
        appState.worktrees[session.id] = [worktree]
        if let link { appState.links[session.id, default: []].append(link) }
        store.mutate { data in
            data.sessions.append(session)
            if let index = data.worktrees.firstIndex(where: { $0.id == worktree.id }) {
                data.worktrees[index] = worktree
            } else {
                data.worktrees.append(worktree)
            }
            if let link { data.links.append(link) }
        }
        CrowLog.info(
            "[spawn-child] created \(session.name) (\(session.id.uuidString)) at \(plan.worktreePath)"
                + (plan.parent.map { ", parent \($0.name) (\($0.id.uuidString))" } ?? "")
                + (moved != nil ? ", took over the parent's worktree" : ""))
        return ChildSpawnCommit(session: session, worktree: worktree, prLink: link, takenFrom: moved)
    }

    /// Undo ``commit(_:appState:store:cap:)``: the session, its link and its
    /// worktree row go, and a taken-over row goes back to the parent as it was.
    /// Nothing else has seen the session yet: its agent hasn't started.
    @MainActor
    static func uncommit(_ committed: ChildSpawnCommit, appState: AppState, store: JSONStore) {
        let id = committed.session.id
        appState.sessions.removeAll { $0.id == id }
        appState.worktrees[id] = nil
        appState.links[id] = nil
        if let row = committed.takenFrom {
            appState.worktrees[row.sessionID, default: []].append(row)
        }
        store.mutate { data in
            data.sessions.removeAll { $0.id == id }
            data.links.removeAll { $0.sessionID == id }
            if let row = committed.takenFrom, let index = data.worktrees.firstIndex(where: { $0.id == row.id }) {
                data.worktrees[index] = row
            } else {
                data.worktrees.removeAll { $0.id == committed.worktree.id }
            }
        }
        CrowLog.info("[spawn-child] took back \(committed.session.name) (\(id.uuidString)): its settings failed")
    }

    // MARK: Finish

    /// Write what `/crow-workspace` writes into the worktree, and the prompt
    /// file, as `setup.sh` names it. Returns the prompt file's path, or nil
    /// when it couldn't be written: the agent gets the prompt directly, so
    /// only a retry with `crow start-agent --prompt-file` needs the file.
    ///
    /// Throws when the settings can't be written. ``run(_:appState:store:)``
    /// then takes the session back. `WorktreeSessionSettings.apply` throws
    /// only from its first step, an atomic write of the settings file, so
    /// the worktree is as it was.
    func finish(_ plan: ChildSpawnPlan, session: Session) async throws -> String? {
        let context = WorktreeSessionSettings.Context(
            sessionID: session.id, sessionName: session.name, slug: plan.slug, branch: plan.branch,
            repo: plan.repoName, workspace: plan.workspace.name, worktreePath: plan.worktreePath)
        do {
            try await WorktreeSessionSettings.apply(
                context, workspace: plan.workspace, attribution: config.attributionTrailers,
                agentKind: session.agentKind, git: io.git)
        } catch {
            let settings = "\(plan.worktreePath)/.claude/settings.local.json"
            throw ChildSpawnRefusal(
                "settings",
                "Couldn't write \(settings): \(error.localizedDescription). Without it the child's commits "
                    + "wouldn't carry its session trailer, so nothing was created"
                    + (Self.isTakeover(plan) ? " and the worktree is still the parent's" : "")
                    + ". Fix or remove that file, then spawn again.")
        }
        let promptPath = "\(devRoot)/.claude/prompts/crow-prompt-\(Self.fileSafe(session.name)).md"
        do {
            try io.writeFile(promptPath, plan.prompt)
            return promptPath
        } catch {
            CrowLog.info("[spawn-child] could not write \(promptPath): \(error.localizedDescription)")
            return nil
        }
    }

    static func isTakeover(_ plan: ChildSpawnPlan) -> Bool {
        if case .takeover = plan.checkout { return true }
        return false
    }

    /// A session name as one file name: `setup.sh`'s prompt file is named
    /// for the session, and a name may hold a `/`.
    static func fileSafe(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let mapped = String(name.unicodeScalars.map { allowed.contains($0) && $0.isASCII ? Character($0) : "-" })
        return mapped.isEmpty ? "child" : mapped
    }

    /// The session whose name the child can't take: the same name, or one
    /// that names the same prompt file (``fileSafe(_:)``, compared without
    /// case, as macOS compares file names). The child's prompt file would
    /// overwrite that session's.
    static func nameClash(_ name: String, sessions: [Session]) -> Session? {
        let file = fileSafe(name).lowercased()
        return sessions.first { $0.name == name || fileSafe($0.name).lowercased() == file }
    }

    static func nameTaken(_ name: String, by holder: Session) -> ChildSpawnRefusal {
        ChildSpawnRefusal(
            "name_taken",
            "Session \(holder.name) (\(holder.id.uuidString)) already has the name \(name), or one that names "
                + "the same prompt file. Pass a different --name.")
    }

    /// The URL the child's `.pr` link stores: GitHub's own `url` for the PR,
    /// because completion looks a link up by GitHub's `url` as an exact
    /// string (`SessionCompletionController`), and the caller may have typed
    /// the owner or repo in another case. The caller's canonical URL is kept
    /// only if GitHub's answer doesn't parse as the same PR.
    static func storedPRURL(fetched: String, asked: MCPSpawnURL) -> String {
        guard let own = try? MCPSpawnURL.parse(fetched, expecting: .pullRequest),
              own.number == asked.number,
              own.host.lowercased() == asked.host.lowercased(),
              own.repo.lowercased() == asked.repo.lowercased()
        else {
            CrowLog.info("[spawn-child] gh gave PR url \(fetched.prefix(200)) for \(asked.canonical); keeping the latter")
            return asked.canonical
        }
        return own.canonical
    }

    static func resultJSON(_ plan: ChildSpawnPlan, committed: ChildSpawnCommit, promptPath: String?) -> [String: JSONValue] {
        var tookOver = false
        if case .takeover = plan.checkout { tookOver = true }
        var result: [String: JSONValue] = [
            "session_id": .string(committed.session.id.uuidString),
            "name": .string(committed.session.name),
            "worktree_path": .string(plan.worktreePath),
            "branch": .string(plan.branch),
            "workspace": .string(plan.workspace.name),
            "repo": .string(plan.repoName),
            "parent_session_id": plan.parent.map { .string($0.id.uuidString) } ?? .null,
            // Whether the parent gets child notices (crow#1831); null with no parent.
            "notify_parent": plan.parent == nil ? .null : .bool(plan.notifyParent),
            "agent_kind": .string(plan.agent.rawValue),
            "permission_mode": .string(plan.permissionMode),
            "took_over_worktree": .bool(tookOver),
            "prompt_path": promptPath.map { .string($0) } ?? .null,
        ]
        if let model = plan.model { result["model"] = .string(model) }
        if let effort = plan.effort { result["effort"] = .string(effort) }
        if let pr = plan.pr {
            result["pr_url"] = .string(pr.url)
            result["pr_number"] = .int(pr.number)
        }
        if let link = committed.prLink { result["pr_link_id"] = .string(link.id.uuidString) }
        return result
    }
}
