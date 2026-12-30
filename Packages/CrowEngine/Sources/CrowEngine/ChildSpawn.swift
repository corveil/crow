import CrowCore
import CrowIPC
import Foundation

/// A ticketless child session that owns one PR (crow#1823).
///
/// A session that would open a second PR starts a child for it instead:
/// `crow spawn-child --repo <repo> --task <text>` for new work, or `crow
/// spawn-child --pr <url>` for a PR that already exists. The child is an
/// ordinary `work` session with no ticket and `parentSessionID` set, so every
/// automation that watches a session's one PR (auto-merge, auto-rebase,
/// auto-respond, PR status, completion on merge) watches the child's. One
/// session, one PR still holds (#946): it is the parent that no longer has to
/// hold two.
///
/// This file holds the pure rules: the request, the refusals, the names, the
/// permission cap and the first message. ``ChildSpawnRunner`` does the git
/// work and creates the session; crowd's `spawn-child` RPC starts its agent.
public enum ChildSpawn {}

// MARK: - Request

/// What `spawn-child` asks for.
public struct ChildSpawnRequest: Equatable, Sendable {
    /// What the child works on: a new task in a repo, or a PR that exists.
    public enum Work: Equatable, Sendable {
        /// New work: a branch off the default branch of `repo`, a clone in
        /// the workspace, briefed with `text`.
        case task(repo: String, text: String)
        /// An open, same-repository GitHub pull request.
        case pr(url: String)
    }

    /// The session spawning it. Nil starts a top-level ticketless session
    /// through the same path (crow#1834); then `workspace` is required for a
    /// task, and no cap or permission ceiling applies.
    public var parentSessionID: UUID?
    /// The workspace's name or id. Nil: the parent's.
    public var workspace: String?
    public var work: Work
    /// The session's name. Nil: the worktree folder's name.
    public var name: String?
    /// The branch a task branches off. Nil: the repo's default branch. Never
    /// with a PR, whose branch already exists.
    public var baseBranch: String?
    /// Whether the parent gets child notices when the child's run ends, its
    /// PR merges or closes, or it needs a person (crow#1831). On by default;
    /// `--no-notify` (`notify: false`) turns it off. Means nothing without a
    /// parent.
    public var notifyParent: Bool
    /// The agent (one the SDK runtime runs), model, effort and permission mode
    /// (crow#1988). Whatever is left out is the parent's or the default's.
    public var choice: AgentStartChoice

    public init(
        parentSessionID: UUID?, workspace: String? = nil, work: Work, name: String? = nil,
        baseBranch: String? = nil, notifyParent: Bool = true, choice: AgentStartChoice = AgentStartChoice()
    ) {
        self.parentSessionID = parentSessionID
        self.workspace = workspace
        self.work = work
        self.name = name
        self.baseBranch = baseBranch
        self.notifyParent = notifyParent
        self.choice = choice
    }
}

/// Why `spawn-child` started nothing. `code` is stable for scripts; `message`
/// says what to do about it.
public struct ChildSpawnRefusal: Error, LocalizedError, Equatable, Sendable {
    public var code: String
    public var message: String

    public init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}

// MARK: - Live children and held PRs

extension ChildSpawn {
    /// A session that still counts: not completed and not archived.
    public static func isLive(_ session: Session) -> Bool {
        session.status != .completed && session.status != .archived
    }

    /// The parent's live children `spawn-child` started
    /// (``Session/isSpawnedChild``), oldest first: the ones that count against
    /// its cap, that `--with-children` stops or archives with it (crow#1831),
    /// and that the web's Stop asks about. A session that only records its
    /// parent isn't one: every ticket a Manager starts does (crow#1986).
    public static func spawnedLiveChildren(of parent: UUID, in sessions: [Session]) -> [Session] {
        sessions.filter { $0.parentSessionID == parent && $0.isSpawnedChild && isLive($0) }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// The refusal for a parent at its cap, listing the live children that
    /// count, or nil.
    public static func capRefusal(parent: Session, sessions: [Session], cap: Int) -> ChildSpawnRefusal? {
        let live = spawnedLiveChildren(of: parent.id, in: sessions)
        guard live.count >= cap else { return nil }
        let list = live.map { "\($0.name) (\($0.id.uuidString), \($0.status.rawValue))" }.joined(separator: "; ")
        return ChildSpawnRefusal(
            "child_cap",
            "\(parent.name) already has \(live.count) live children from spawn-child, the most one session may have "
                + "(defaults.maxLiveChildren = \(cap)): \(list). Complete or archive one first, or raise the cap "
                + "with crow defaults set --max-live-children N.")
    }

    /// A pull request URL reduced to `owner/repo#number`, lowercased, or nil
    /// when it isn't a GitHub pull request URL. Two spellings of one PR (a
    /// trailing `/files`, a fragment, a different case) compare equal.
    public static func prKey(_ url: String) -> String? {
        guard let parsed = try? MCPSpawnURL.parse(url, expecting: .pullRequest) else { return nil }
        return "\(parsed.repo.lowercased())#\(parsed.number)"
    }

    /// The live session that holds the PR `key` as its `pr` link, or nil.
    /// Only a session's own (primary) PR link counts: it is the one the
    /// automations read.
    public static func holder(
        ofPR key: String, sessions: [Session], links: [UUID: [SessionLink]]
    ) -> Session? {
        sessions.first { session in
            guard isLive(session) else { return false }
            return (links[session.id] ?? []).contains {
                $0.linkType == .pr && !$0.isSecondary && prKey($0.url) == key
            }
        }
    }
}

// MARK: - Stopping and archiving with children (crow#1831)

extension ChildSpawn {
    /// `with_children` on `interrupt` and `set-status`: absent or null reads
    /// as false; anything but a boolean is refused.
    public static func withChildren(_ params: [String: JSONValue]) throws -> Bool {
        guard let raw = params["with_children"], raw != .null else { return false }
        guard let value = raw.boolValue else {
            throw ChildSpawnRefusal("bad_request", "with_children must be true or false")
        }
        return value
    }

    /// The live children by name and id, for a message.
    static func childList(_ children: [Session]) -> String {
        children.map { "\($0.name) (\($0.id.uuidString))" }.joined(separator: ", ")
    }

    /// "1 child", "3 children".
    public static func childCount(_ count: Int) -> String {
        count == 1 ? "1 child" : "\(count) children"
    }

    /// What archiving a parent says when it leaves live children running:
    /// the question the web would ask, and the command that answers yes.
    public static func archiveWarning(parent: Session, children: [Session]) -> String {
        "Session \(parent.name) is archived, and its \(childCount(children.count)) still "
            + (children.count == 1 ? "runs" : "run") + ": \(childList(children)). "
            + "Also archive its \(childCount(children.count))? Run: crow set-status --session "
            + "\(parent.id.uuidString) archived --with-children"
    }
}

// MARK: - Permission mode, model and effort

extension ChildSpawn {
    /// The mode the child's agent starts in: the one a work session starts in
    /// (`plan`, or `auto` with `coderViewAutoPermissionMode`), except never
    /// `auto` when the parent isn't in `auto` (it starts in `plan` then). A
    /// child can't run with more autonomy than the session that made it.
    public static func permissionMode(parent: Session?, config: AppConfig) -> String {
        let work = AgentRuntimePermissionMode.initial(
            for: .work, coderViewAutoPermissionMode: config.coderViewAutoPermissionMode)
        guard work == "auto", let parent else { return work }
        return parentPermissionMode(parent, config: config) == "auto" ? "auto" : "plan"
    }

    /// ``permissionMode(parent:config:)``, or the mode asked for (crow#1988).
    /// A child may ask for less than its parent has, never for more.
    public static func permissionMode(
        asked: String?, parent: Session?, config: AppConfig
    ) throws -> String {
        guard let asked else { return permissionMode(parent: parent, config: config) }
        if let parent {
            let own = parentPermissionMode(parent, config: config)
            guard AgentStartChoice.autonomy(of: asked) <= AgentStartChoice.autonomy(of: own) else {
                throw ChildSpawnRefusal(
                    "permission_mode",
                    "A child can't start with more autonomy than its parent: \(parent.name) is in \(own) mode, so "
                        + "its child can't start in \(asked).")
            }
        }
        return asked
    }

    /// The parent's permission mode: the one its SDK runtime holds, or for a
    /// session that never started on it (a terminal session), the mode its
    /// launch used for its kind.
    public static func parentPermissionMode(_ parent: Session, config: AppConfig) -> String {
        // An OpenCode parent asked for `auto` runs in `default`, unless the
        // operator chose for its kind to run without asking (crow#2039). Grok
        // Build and Antigravity have an auto mode in a terminal, and none on
        // the SDK runtime (crow#2042, crow#2044).
        let asked = askedPermissionMode(parent, config: config)
        if parent.agentKind == .grok || parent.agentKind == .antigravity, parent.agentRuntime != .sdk { return asked }
        return AgentRuntimePermissionMode.effective(
            asked, for: parent.agentKind,
            withoutAsking: runsWithoutAsking(parent, config: config))
    }

    private static func runsWithoutAsking(_ parent: Session, config: AppConfig) -> Bool {
        parent.agentRuntime == .sdk && config.sdkRuntime.runsWithoutAsking(agent: parent.agentKind, kind: parent.kind)
    }

    private static func askedPermissionMode(_ parent: Session, config: AppConfig) -> String {
        if let mode = parent.agentPermissionMode { return mode }
        let withoutAsking = runsWithoutAsking(parent, config: config)
        if parent.kind == .job {
            return AgentRuntimePermissionMode.job(
                autoPermissionMode: config.jobsAutoPermissionMode, withoutAsking: withoutAsking)
        }
        return AgentRuntimePermissionMode.initial(
            for: parent.kind, coderViewAutoPermissionMode: config.coderViewAutoPermissionMode,
            reviewAutoPermissionMode: config.reviewAutoPermissionMode,
            managerAutoPermissionMode: config.managerAutoPermissionMode, withoutAsking: withoutAsking)
    }

    /// The model and effort the child inherits: the parent's, when the parent
    /// runs the child's agent and chose them for it (not for another before a
    /// handoff, crow#1872); nil (the work session default) otherwise. A model
    /// or effort asked for wins, and a model asked for brings no effort along:
    /// the parent's may be one that model lacks (crow#1988).
    public static func inheritedOptions(
        parent: Session?, agent: AgentKind = .claudeCode, choice: AgentStartChoice = AgentStartChoice()
    ) -> (model: String?, effort: String?) {
        guard let parent, parent.agentKind == agent else { return (choice.model, choice.effort) }
        return (
            choice.model ?? parent.currentAgentModel,
            choice.effort ?? (choice.model == nil ? parent.currentAgentEffort : nil))
    }
}

// MARK: - Names

extension ChildSpawn {
    /// The most suffixes a task's slug tries (`-2` … `-50`) before giving up.
    static let maxSuffix = 50

    /// A task's slug: the task's first four non-stopwords, as `start-work`
    /// makes a title's (``StartWork/slug(fromTitle:)``), or `task` when it
    /// yields none. An MCP caller's `[via MCP: …] ` marker isn't part of it.
    public static func taskSlug(_ task: String) -> String {
        var text = Substring(task)
        if text.hasPrefix("[via MCP:"), let close = text.firstIndex(of: "]") {
            text = text[text.index(after: close)...]
        }
        let slug = StartWork.slug(fromTitle: String(text))
        return slug.isEmpty ? "task" : slug
    }

    /// The slug with its collision suffix: `slug`, `slug-2`, `slug-3`, …
    public static func suffixed(_ slug: String, _ attempt: Int) -> String {
        attempt <= 1 ? slug : "\(slug)-\(attempt)"
    }

    /// A task's folder and branch: `{repo}-{slug}` on `feature/{slug}`, as
    /// `/crow-workspace` names a ticketless worktree.
    public static func taskNames(repo: String, slug: String) -> (directory: String, branch: String) {
        ("\(repo.lowercased())-\(slug)", "feature/\(slug)")
    }

    /// A PR's folder: `{repo}-pr-{number}-{slug}`, the slug from its title,
    /// or `{repo}-pr-{number}` when the title yields none.
    public static func prDirectory(repo: String, number: Int, title: String) -> String {
        let slug = StartWork.slug(fromTitle: title)
        let base = "\(repo.lowercased())-pr-\(number)"
        return slug.isEmpty ? base : "\(base)-\(slug)"
    }
}

// MARK: - First message

extension ChildSpawn {
    /// The rule every child's first message ends with.
    public static func onePRRule(repo: String) -> String {
        """
        One session, one PR. Open at most one pull request from this session: Crow watches only one per \
        session. If the work needs another (a second repo, or a separate change), don't open it here. \
        Start a child session for it with `crow spawn-child --repo <repo> --task "<what it should do>"` \
        (for example `--repo \(repo)`), or `crow spawn-child --pr <url>` for a pull request that already \
        exists. Each child gets its own worktree, owns its own PR, and runs with your session as its parent.
        """
    }

    /// The first message of a child started on a task.
    public static func taskPrompt(
        task: String, parentName: String?, repo: String, worktreePath: String, branch: String, base: String
    ) -> String {
        let origin = parentName.map { "Session \"\($0)\" started you as a child session" }
            ?? "Crow started you as a session"
        return """
        \(task)

        ---

        \(origin) with `crow spawn-child`. You have no ticket: the text above is your brief. You work in \
        \(worktreePath), on branch \(branch), which starts from origin/\(base). When the change is ready, \
        push the branch and open one pull request from it against \(base). Crow links that PR to this \
        session by its branch and watches it as it watches any session's: CI, reviews, auto-merge, and \
        completion when it merges.

        \(prBodyRule)

        \(onePRRule(repo: repo))
        """
    }

    /// What a ticketless PR's body must say, since no ticket says it (ADR
    /// 0039 rule 5). Review can send the PR back for lacking either part.
    public static let prBodyRule = """
        With no ticket, the PR body is the only record of why this change exists, so write it yourself, \
        not with `gh pr create --fill`. It must give the brief above (quote it, or summarize it if it is \
        long) and say how you verified the change: the tests you ran or added and what they showed, or \
        what you checked by hand. A reviewer can send the PR back for lacking either.
        """

    /// The first message of a child started on a PR.
    public static func prPrompt(
        number: Int, title: String, url: String, branch: String, parentName: String?, repo: String,
        worktreePath: String
    ) -> String {
        let origin = parentName.map { "Session \"\($0)\" started you as a child session" }
            ?? "Crow started you as a session"
        return """
        You own PR #\(number), "\(title)": \(url)

        \(origin) with `crow spawn-child` to look after this pull request. Its branch, \(branch), is \
        checked out in \(worktreePath). Keep it green and answer its reviews: when a check fails, fix it; \
        when a reviewer asks for a change, make it, or reply saying why not; push to \(branch). Crow \
        already links the PR to this session, so its automation watches it, and this session completes \
        when the PR merges.

        Start by reading where it stands: `gh pr view \(url) --comments` and `gh pr checks \(url)`.

        \(onePRRule(repo: repo))
        """
    }
}

// MARK: - Worktree lists

extension ChildSpawn {
    /// One entry of `git worktree list --porcelain`.
    public struct ListedWorktree: Equatable, Sendable {
        public var path: String
        /// The branch's short name, or nil for a detached HEAD.
        public var branch: String?
    }

    /// Parse `git worktree list --porcelain`.
    public static func parseWorktreeList(_ text: String) -> [ListedWorktree] {
        var out: [ListedWorktree] = []
        var current: ListedWorktree?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("worktree ") {
                if let current { out.append(current) }
                current = ListedWorktree(path: String(line.dropFirst("worktree ".count)), branch: nil)
            } else if line.hasPrefix("branch "), current != nil {
                let ref = String(line.dropFirst("branch ".count))
                current?.branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
            }
        }
        if let current { out.append(current) }
        return out
    }

    /// The path with symlinks resolved and `.`/`..` collapsed, for comparing
    /// what git prints with what Crow stored.
    public static func samePath(_ a: String, _ b: String) -> Bool {
        func norm(_ p: String) -> String {
            URL(fileURLWithPath: p).resolvingSymlinksInPath().standardizedFileURL.path
        }
        return norm(a) == norm(b)
    }
}

// MARK: - RPC params

extension ChildSpawn {
    /// The `spawn-child` params as a request: `parent_session_id` (optional),
    /// `workspace`, exactly one of `task` (with `repo`) or `pr_url`, `name`,
    /// `base_branch`, `notify` (a boolean, default true), and the agent,
    /// model, effort and permission mode of ``AgentStartChoice``. A malformed
    /// request is a refusal with code `bad_request`.
    public static func request(from params: [String: JSONValue]) throws -> ChildSpawnRequest {
        func text(_ key: String) throws -> String? {
            guard let raw = params[key], raw != .null else { return nil }
            guard let value = raw.stringValue else { throw ChildSpawnRefusal("bad_request", "\(key) must be a string") }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : value
        }
        var parent: UUID?
        if let raw = try text("parent_session_id") {
            guard let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespaces)) else {
                throw ChildSpawnRefusal("bad_request", "parent_session_id must be a session UUID")
            }
            parent = id
        }
        let task = try text("task")
        let repo = try text("repo")
        let prURL = try text("pr_url")
        let work: ChildSpawnRequest.Work
        switch (task, prURL) {
        case (let task?, nil):
            guard let repo else {
                throw ChildSpawnRefusal("bad_request", "task needs repo: the workspace repo the child works in")
            }
            work = .task(repo: repo, text: task)
        case (nil, let url?):
            if repo != nil {
                throw ChildSpawnRefusal("bad_request", "repo goes with task; a PR names its own repo")
            }
            work = .pr(url: url.trimmingCharacters(in: .whitespacesAndNewlines))
        case (nil, nil):
            throw ChildSpawnRefusal("bad_request", "Pass task (with repo) for new work, or pr_url for an open PR")
        case (.some, .some):
            throw ChildSpawnRefusal("bad_request", "Pass task or pr_url, not both: a child owns one PR")
        }
        var notify = true
        if let raw = params["notify"], raw != .null {
            guard let value = raw.boolValue else { throw ChildSpawnRefusal("bad_request", "notify must be true or false") }
            notify = value
        }
        let choice: AgentStartChoice
        do { choice = try AgentStartChoice(params: params) } catch let invalid as AgentStartChoice.Invalid {
            throw ChildSpawnRefusal("bad_request", invalid.message)
        }
        return ChildSpawnRequest(
            parentSessionID: parent, workspace: try text("workspace"), work: work, name: try text("name"),
            baseBranch: try text("base_branch"), notifyParent: notify, choice: choice)
    }
}
