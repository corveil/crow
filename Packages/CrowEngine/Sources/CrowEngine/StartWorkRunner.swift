import CrowCore
import CrowIPC
import Foundation

/// A fetched ticket or pull request.
public struct StartWorkIssue: Equatable, Sendable {
    public var title: String
    public var body: String?
    /// `user.login` / `author.username`.
    public var author: String?
    /// GitHub's issues API also serves pull requests; `start-work` refuses one.
    public var isPullRequest: Bool
    /// The comments (and, for a PR, its reviews), oldest first. Nil when they
    /// were not asked for, or their read failed (``commentsFailed``).
    public var comments: [StartWorkComment]?
    public var commentsFailed: Bool

    public init(
        title: String, body: String?, author: String?, isPullRequest: Bool = false,
        comments: [StartWorkComment]? = nil, commentsFailed: Bool = false
    ) {
        self.title = title
        self.body = body
        self.author = author
        self.isPullRequest = isPullRequest
        self.comments = comments
        self.commentsFailed = commentsFailed
    }
}

public struct StartWorkIOError: Error, Equatable, Sendable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// One `setup.sh` run: its exit status, its stdout (the JSON result) and its
/// stderr (its log).
public struct StartWorkSetupRun: Equatable, Sendable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Everything `start-work` reads or runs, injected so tests use fixtures and
/// never touch live data (ADR 0012). ``live(jiraAuthorization:)`` is the real one.
public struct StartWorkIO: Sendable {
    /// The ticket, with its comments when `comments` is true.
    public var fetchIssue: @Sendable (_ ticket: StartWorkTicket, _ comments: Bool) async -> Result<StartWorkIssue, StartWorkIOError>
    /// The signed-in user's login on the code host; nil when unreadable.
    public var signedInLogin: @Sendable (_ code: StartWorkCodeRepo) async -> String?
    /// The repo's default branch (`defaultBranchRef`); nil when unreadable.
    public var defaultBranch: @Sendable (_ code: StartWorkCodeRepo) async -> String?
    /// Open PRs (MRs) that may be the ticket's: those its number or key finds,
    /// and those that close it. ``StartWork/selectPR(_:ticketToken:)`` decides.
    public var openPRs: @Sendable (_ code: StartWorkCodeRepo, _ ticket: StartWorkTicket) async -> Result<[StartWorkPR], StartWorkIOError>
    /// A PR's title, body and author, with its comments and reviews when asked.
    public var fetchPR: @Sendable (_ code: StartWorkCodeRepo, _ number: Int, _ comments: Bool) async -> Result<StartWorkIssue, StartWorkIOError>
    /// The main clones a workspace folder leads to, in it or through its
    /// linked worktrees (`StartWorkCloneScan.scan`, crow#1861).
    public var listClones: @Sendable (_ workspaceDir: String) -> [StartWorkClone]
    public var readFile: @Sendable (_ path: String) -> String?
    public var fileExists: @Sendable (_ path: String) -> Bool
    /// Write a file, creating its folder.
    public var writeFile: @Sendable (_ path: String, _ contents: String) throws -> Void
    /// `git <args>` in `cwd`; stdout on success.
    public var git: @Sendable (_ args: [String], _ cwd: String) async -> Result<String, StartWorkIOError>
    /// `bash <script> <args>` in `cwd`, with `env` set over crowd's own
    /// environment.
    public var runSetup: @Sendable (
        _ script: String, _ args: [String], _ env: [String: String], _ cwd: String
    ) async -> StartWorkSetupRun
    /// `bash <script> --fetch-only` for one clone: `git fetch origin`, under
    /// the lock `setup.sh`'s own fetches take. Nil: `setup.sh` fetches.
    public var fetchOrigin: (@Sendable (_ script: String, _ clone: String) async -> StartWorkSetupRun)?

    public init(
        fetchIssue: @escaping @Sendable (StartWorkTicket, Bool) async -> Result<StartWorkIssue, StartWorkIOError>,
        signedInLogin: @escaping @Sendable (StartWorkCodeRepo) async -> String?,
        defaultBranch: @escaping @Sendable (StartWorkCodeRepo) async -> String?,
        openPRs: @escaping @Sendable (StartWorkCodeRepo, StartWorkTicket) async -> Result<[StartWorkPR], StartWorkIOError>,
        fetchPR: @escaping @Sendable (StartWorkCodeRepo, Int, Bool) async -> Result<StartWorkIssue, StartWorkIOError>,
        listClones: @escaping @Sendable (String) -> [StartWorkClone],
        readFile: @escaping @Sendable (String) -> String?,
        fileExists: @escaping @Sendable (String) -> Bool,
        writeFile: @escaping @Sendable (String, String) throws -> Void,
        git: @escaping @Sendable ([String], String) async -> Result<String, StartWorkIOError>,
        runSetup: @escaping @Sendable (String, [String], [String: String], String) async -> StartWorkSetupRun,
        fetchOrigin: (@Sendable (String, String) async -> StartWorkSetupRun)? = nil
    ) {
        self.fetchIssue = fetchIssue
        self.signedInLogin = signedInLogin
        self.defaultBranch = defaultBranch
        self.openPRs = openPRs
        self.fetchPR = fetchPR
        self.listClones = listClones
        self.readFile = readFile
        self.fileExists = fileExists
        self.writeFile = writeFile
        self.git = git
        self.runSetup = runSetup
        self.fetchOrigin = fetchOrigin
    }
}

/// Worktree paths a `start-work` is setting up right now, in this process.
///
/// The RPC lane serializes one URL string, but two spellings of one ticket
/// (a trailing slash, a fragment) are different lanes and the same path. Both
/// would pass the "path exists" check before either created it, and the
/// second `setup.sh`'s worktree-add retry would force-remove the first's
/// worktree. A claim makes the second a `resolve_names` refusal instead.
public final class StartWorkClaims: @unchecked Sendable {
    public static let shared = StartWorkClaims()
    private let lock = NSLock()
    private var paths: Set<String> = []

    public init() {}

    /// False when `path` is already claimed.
    func claim(_ path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return paths.insert(path).inserted
    }

    func release(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        paths.remove(path)
    }
}

/// What `crow start-work` asks for.
public struct StartWorkRequest: Equatable, Sendable {
    public var url: String
    public var explore: Bool
    public var unattended: Bool
    /// `terminal`, `sdk`, or nil for the configured default.
    public var runtime: String?
    /// The session that asked (crow#1820): `crow start-work`'s
    /// `$CROW_SESSION_ID`. Nil for crowd's own dispatches (the board,
    /// Scratch, MCP, the label watchers), which record no parent.
    public var callerSessionID: UUID?
    /// The only workspace the ticket may be set up in, by name: a Corveil
    /// dispatch run's, which it was approved for (crow#1824). When step 2
    /// places the ticket anywhere else, nothing is set up (`workspace_pin`).
    public var workspace: String?

    public init(
        url: String, explore: Bool = false, unattended: Bool = false, runtime: String? = nil,
        callerSessionID: UUID? = nil, workspace: String? = nil
    ) {
        self.url = url
        self.explore = explore
        self.unattended = unattended
        self.runtime = runtime
        self.callerSessionID = callerSessionID
        self.workspace = workspace
    }
}

/// Runs a deterministic `start-work` (crow#1803): steps 1–9 of the ticket,
/// each mirroring a section of the `crow-workspace` skill, with no LLM call.
///
/// Setup itself is `setup.sh`, called as the skill calls it, not a port: the
/// script stays the one implementation of the worktree, session, settings,
/// commit hook, housekeeping and six agent launchers, and its tests keep
/// covering what `start-work` runs. The result is `setup.sh`'s JSON, plus
/// `retries`, the known errors (step 9) retried on the way.
public struct StartWorkRunner: Sendable {
    public let devRoot: String
    public let config: AppConfig
    public let io: StartWorkIO
    let claims: StartWorkClaims
    /// Fetches in one clone, one at a time, `spawn-child`'s too.
    let fetchGate: ChildSpawnFetchGate

    public init(
        devRoot: String, config: AppConfig, io: StartWorkIO, claims: StartWorkClaims = .shared,
        fetchGate: ChildSpawnFetchGate = .shared
    ) {
        self.devRoot = devRoot.hasSuffix("/") ? String(devRoot.dropLast()) : devRoot
        self.config = config
        self.io = io
        self.claims = claims
        self.fetchGate = fetchGate
    }

    public var scriptPath: String { "\(devRoot)/.claude/skills/crow-workspace/setup.sh" }

    /// The known errors `start-work` or its `setup.sh` retries, each at most
    /// once per run.
    public enum Retry: String, Sendable, CaseIterable {
        /// CROW-1218: `add-worktree` succeeded but `list-worktrees` was still
        /// empty at launch. Retried with `--session-id`.
        case missingWorktree = "crow-1218-missing-worktree"
        /// The branch is checked out in another worktree that is clean and
        /// matches origin: that worktree is switched to a detached HEAD.
        case branchCheckedOut = "branch-checked-out"
        /// A session was created before a step that can pass on a second try
        /// (`set_ticket`, `add_worktree`, `new_terminal`, reading the runtime).
        case partialSession = "partial-session"
        /// crow#1935: crowd didn't answer `new-session`. `setup.sh` retries it
        /// itself, with the same request key, and reports it in its own
        /// `retries`; the runner only passes the name on.
        case newSessionReplyLost = "new-session-reply-lost"
        /// `git fetch origin` failed, such as when another fetch in the clone
        /// moved the same ref (crow#1934). `setup.sh` retries this one itself,
        /// so its other callers get it too, and reports it in its result. The
        /// fetch ``prepare(_:)`` starts early counts as the first try.
        case gitFetch = "git-fetch"
    }

    /// The steps a partial session resumes from with `--session-id`.
    static let resumableSteps: Set<String> = ["set_ticket", "add_worktree", "new_terminal"]

    public func run(_ request: StartWorkRequest) async -> [String: JSONValue] {
        var retries: [Retry] = []
        do {
            let plan = try await prepare(request)
            defer { claims.release(plan.names.worktreePath) }
            if plan.earlyFetch == .failed { retries.append(.gitFetch) }
            do {
                return try await setUp(plan, request: request, retries: &retries)
            } catch var failure as StartWorkFailure {
                failure.workspace = failure.workspace ?? plan.placement.workspace.name
                throw failure
            }
        } catch let failure as StartWorkFailure {
            return Self.errorJSON(failure, retries: retries)
        } catch {
            return Self.errorJSON(StartWorkFailure("start_work", String(describing: error)), retries: retries)
        }
    }

    // MARK: Steps 1–7

    /// Everything `setup.sh` needs, worked out before it runs.
    struct Plan: Sendable {
        var placement: StartWorkPlacement
        var title: String
        var names: StartWork.Names
        var pr: StartWorkPR?
        var baseBranch: String
        var promptPath: String
        var earlyFetch = EarlyFetch.notMade
    }

    /// The `git fetch` that ran beside step 3's reads.
    enum EarlyFetch: Sendable {
        /// `setup.sh` fetches.
        case notMade
        case fetched
        /// `setup.sh` fetches, and reports the error if that fails too.
        case failed
    }

    func prepare(_ request: StartWorkRequest) async throws -> Plan {
        if let runtime = request.runtime, !["terminal", "sdk"].contains(runtime) {
            throw StartWorkFailure("parse_args", "runtime must be one of: terminal, sdk")
        }
        // 1. The URL.
        let gitLabHosts = Set(config.workspaces.compactMap { $0.host?.lowercased() }.filter { !$0.isEmpty })
        let parsed = try StartWork.parseTicketURL(request.url, gitLabHosts: gitLabHosts)

        // 2. The workspace and clone.
        var clones: [UUID: [StartWorkClone]] = [:]
        for workspace in config.workspaces {
            clones[workspace.id] = io.listClones("\(devRoot)/\(workspace.name)")
        }
        let placement = try StartWorkPlacement.resolve(
            ticket: parsed, config: config, devRoot: devRoot, clones: clones)
        if let pinned = request.workspace, placement.workspace.name.lowercased() != pinned.lowercased() {
            // Not the resolved workspace's name: the request may come from
            // another org, and the reason may go back to it.
            throw StartWorkFailure(
                "workspace_pin",
                "This ticket would be set up in another workspace on this machine, not in \(pinned), the one this "
                    + "start is for (its repo's clone isn't in \(pinned)'s folder). Nothing was set up.")
        }
        do {
            return try await prepare(request, placement: placement, clones: clones)
        } catch var failure as StartWorkFailure {
            // Past step 2, every failure names its workspace (crow#1806).
            failure.workspace = failure.workspace ?? placement.workspace.name
            throw failure
        }
    }

    /// Steps 3–7, once the workspace and clone are known.
    private func prepare(
        _ request: StartWorkRequest, placement: StartWorkPlacement, clones: [UUID: [StartWorkClone]]
    ) async throws -> Plan {
        let ticket = placement.ticket
        let code = placement.code

        // 3. Fetch. On trackers that don't say who their members are, an
        // unattended start reads no comments at all (4).
        let embedsTicketComments = !(request.unattended && ticket.provider != .github)
        // These don't need each other, so they run at once, with the fetch
        // `setup.sh` would make later. Each is a Task and not an `async let`,
        // which a throw below would wait for: a failed read is reported at
        // once, in the order the reads were always made, and the others
        // finish by themselves.
        let io = self.io
        let issueRead = Task { await io.fetchIssue(ticket, embedsTicketComments) }
        let loginRead = request.unattended && code.provider == .github ? Task { await io.signedInLogin(code) } : nil
        let branchRead = Task { await io.defaultBranch(code) }
        let prsRead = Task { await io.openPRs(code, ticket) }
        let originFetch = fetchEarly(clone: placement.clone.path)

        let issue: StartWorkIssue
        switch await issueRead.value {
        case .success(let fetched): issue = fetched
        case .failure(let error):
            throw StartWorkFailure("fetch_ticket", "Could not read \(ticket.url): \(error.description.prefix(300))")
        }
        if issue.isPullRequest {
            throw StartWorkFailure(
                "parse_url", "\(ticket.url) is a pull request; start-work takes an issue URL and finds its pull request itself")
        }
        let signedIn = await loginRead?.value ?? nil

        var baseBranch = await branchRead.value
        if baseBranch == nil {
            baseBranch = await localDefaultBranch(clone: placement.clone.path)
        }
        let base = baseBranch.flatMap { Self.isSafeRef($0) ? $0 : nil } ?? "main"

        let found: [StartWorkPR]
        switch await prsRead.value {
        case .success(let prs): found = prs
        case .failure(let error):
            throw StartWorkFailure(
                "fetch_ticket", "Could not list open pull requests on \(code.slug): \(error.description.prefix(300))")
        }
        let pr = StartWork.selectPR(found, ticketToken: ticket.nameToken)
        if let pr, !Self.isSafeRef(pr.headRefName) {
            throw StartWorkFailure("fetch_ticket", "PR #\(pr.number)'s branch name can't be used safely: \(pr.headRefName.prefix(100))")
        }

        var prItem: StartWorkPrompt.Item?
        if let pr {
            let embedsPRComments = !(request.unattended && code.provider != .github)
            switch await io.fetchPR(code, pr.number, embedsPRComments) {
            case .success(let fetched):
                prItem = StartWorkPrompt.Item(
                    title: fetched.title, url: pr.url, body: fetched.body,
                    comments: comments(fetched, embeds: embedsPRComments, unattended: request.unattended, signedIn: signedIn),
                    author: fetched.author)
            case .failure:
                prItem = StartWorkPrompt.Item(
                    title: pr.title, url: pr.url,
                    body: "_(PR pre-fetch failed — run the command below to retrieve.)_",
                    comments: .fetchFailed, author: nil)
            }
        }

        // 6. Names.
        let workspace = placement.workspace
        let names = StartWork.names(
            repo: placement.clone.name, ticketToken: ticket.nameToken,
            slug: StartWork.slug(fromTitle: issue.title), explore: request.explore,
            prBranch: request.explore ? nil : pr?.headRefName, devRoot: devRoot, workspace: workspace.name)
        // A deterministic name comes out the same for the same ticket. Never
        // let a second start reach `setup.sh`, whose worktree-add retry
        // force-removes whatever is at the path.
        guard claims.claim(names.worktreePath) else {
            throw StartWorkFailure(
                "resolve_names", "\(names.worktreePath) is being set up by another start-work right now.")
        }
        var claimed = true
        defer { if claimed { claims.release(names.worktreePath) } }
        if io.fileExists(names.worktreePath) {
            throw StartWorkFailure(
                "resolve_names",
                "\(names.worktreePath) already exists: another session may already work this ticket. Finish or delete it first.")
        }

        // 5. Repo descriptions and custom instructions; 7. the prompt.
        var rows = [StartWorkPrompt.Row(
            repo: placement.clone.name, path: names.worktreePath, branch: names.branch,
            description: description(of: placement.clone.path))]
        let own = clones[workspace.id] ?? []
        for pattern in workspace.alwaysInclude where !pattern.contains("*") {
            guard let extra = own.first(where: { $0.remote?.slug == pattern.lowercased() }),
                  extra.path != placement.clone.path, !rows.contains(where: { $0.path == extra.path }) else { continue }
            rows.append(StartWorkPrompt.Row(
                repo: extra.name, path: extra.path, branch: "-", description: description(of: extra.path)))
        }
        let workKind = config.agentsByKind[SessionKind.work.rawValue] ?? config.defaultAgentKind
        let prompt = StartWorkPrompt(
            ticket: ticket, code: code,
            issue: StartWorkPrompt.Item(
                title: issue.title, url: ticket.url, body: issue.body,
                comments: comments(issue, embeds: embedsTicketComments, unattended: request.unattended, signedIn: signedIn),
                author: issue.author),
            pr: pr.flatMap { pr in prItem.map { (pr, $0) } },
            rows: rows, baseBranch: base, explore: request.explore, unattended: request.unattended,
            signedInLogin: signedIn, customInstructions: StartWork.customInstructions(for: workspace),
            agentDisplayName: CrowAttribution.agentDisplayName(for: workKind))

        let promptPath = "\(devRoot)/.claude/prompts/crow-prompt-\(names.sessionName).md"
        do {
            try io.writeFile(promptPath, prompt.render())
        } catch {
            throw StartWorkFailure("write_prompt", "Could not write \(promptPath): \(error)")
        }
        let earlyFetch = await originFetch?.value ?? .notMade
        // The claim now belongs to `run`, which releases it after setup.
        claimed = false
        return Plan(
            placement: placement, title: issue.title, names: names, pr: pr,
            baseBranch: base, promptPath: promptPath, earlyFetch: earlyFetch)
    }

    /// Start `setup.sh`'s `git fetch origin` now. Nil when the IO has none.
    private func fetchEarly(clone: String) -> Task<EarlyFetch, Never>? {
        guard let fetchOrigin = io.fetchOrigin else { return nil }
        let script = scriptPath, gate = fetchGate
        return Task {
            let run = await gate.queued(in: clone) { await fetchOrigin(script, clone) }
            if run.exitCode == 0 { return .fetched }
            let message = Self.parseSetupResult(run.stdout)?["message"]?.stringValue ?? "exit \(run.exitCode)"
            CrowLog.automation("start-work: early fetch in \(clone) failed, setup.sh fetches: \(message.prefix(200))")
            return .failed
        }
    }

    /// The comments block for a fetched ticket or PR (step 4).
    private func comments(
        _ item: StartWorkIssue, embeds: Bool, unattended: Bool, signedIn: String?
    ) -> StartWorkComments {
        guard embeds else { return .trackerWithheld }
        guard let comments = item.comments, !item.commentsFailed else { return .fetchFailed }
        return .items(StartWork.filterComments(
            comments, unattended: unattended, author: item.author, signedInLogin: signedIn))
    }

    private func description(of clonePath: String) -> String {
        StartWork.repoDescription(
            claudeMD: io.readFile("\(clonePath)/CLAUDE.md"), readme: io.readFile("\(clonePath)/README.md"))
    }

    /// `origin/HEAD` in the clone, when the code host couldn't say.
    private func localDefaultBranch(clone: String) async -> String? {
        guard case .success(let out) = await io.git(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], clone)
        else { return nil }
        let ref = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return ref.hasPrefix("origin/") ? String(ref.dropFirst("origin/".count)) : nil
    }

    static func isSafeRef(_ ref: String) -> Bool {
        !ref.isEmpty && !ref.hasPrefix("-") && !ref.contains("..")
            && ref.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/_.-".contains($0)) }
    }

    // MARK: Steps 8–9

    /// `originFetched`: only for the first run. A retry fetches again.
    func setupArgs(
        _ plan: Plan, request: StartWorkRequest, sessionID: String?, originFetched: Bool = false
    ) -> [String] {
        let placement = plan.placement
        let ticket = placement.ticket
        var args = [
            "--dev-root", devRoot,
            "--workspace", placement.workspace.name,
            "--repo", placement.clone.name,
            "--repo-path", placement.clone.path,
            "--slug", plan.names.slugArg,
            "--branch", plan.names.branch,
            "--worktree-path", plan.names.worktreePath,
            "--base-branch", plan.baseBranch,
            "--session-name", plan.names.sessionName,
            "--provider", placement.code.provider.rawValue,
            "--cli", placement.code.cli,
            "--ticket-url", ticket.url,
            "--ticket-title", plan.title,
            "--ticket-number", String(ticket.number),
            "--prompt-content", plan.promptPath,
            "--primary",
        ]
        if placement.code.provider == .gitlab { args += ["--host", placement.code.host] }
        if request.explore { args.append("--explore") }
        if let runtime = request.runtime { args += ["--runtime", runtime] }
        if let pr = plan.pr, !request.explore {
            args += ["--pr-number", String(pr.number), "--pr-url", pr.url, "--pr-branch", pr.headRefName]
        }
        if let sessionID { args += ["--session-id", sessionID] }
        if originFetched { args.append("--origin-fetched") }
        return args
    }

    /// What `setup.sh` runs with over crowd's environment (crow#1820). Its
    /// `crow new-session` sends `$CROW_SESSION_ID` as the new session's
    /// caller, so it is always set here: to the session that ran `crow
    /// start-work`, or blank. Blank, a variable crowd itself inherited (a dev
    /// build started from inside a Crow session) can never become a parent.
    static func setupEnvironment(_ request: StartWorkRequest) -> [String: String] {
        ["CROW_SESSION_ID": request.callerSessionID?.uuidString ?? ""]
    }

    func setUp(_ plan: Plan, request: StartWorkRequest, retries: inout [Retry]) async throws -> [String: JSONValue] {
        var sessionID: String?
        var originFetched = plan.earlyFetch == .fetched
        while true {
            let run = await io.runSetup(
                scriptPath, setupArgs(plan, request: request, sessionID: sessionID, originFetched: originFetched),
                Self.setupEnvironment(request), devRoot)
            originFetched = false
            guard let result = Self.parseSetupResult(run.stdout) else {
                let log = run.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw StartWorkFailure(
                    "setup", "setup.sh printed no result (exit \(run.exitCode)): \(String(log.suffix(400)))",
                    sessionID: sessionID)
            }
            for retry in Self.scriptRetries(result) where !retries.contains(retry) {
                retries.append(retry)
            }
            if result["status"]?.stringValue == "ok" {
                var ok = result
                ok["retries"] = .array(retries.map { .string($0.rawValue) })
                return ok
            }
            let step = result["step"]?.stringValue ?? "setup"
            let message = result["message"]?.stringValue ?? ""
            if case .object(let partial)? = result["partial"], let id = partial["session_id"]?.stringValue, !id.isEmpty {
                sessionID = id
            }
            if let retry = await retryFor(step: step, message: message, sessionID: sessionID, plan: plan, used: retries) {
                CrowLog.automation("start-work: \(plan.names.sessionName): retrying \(retry.rawValue) after \(step)")
                retries.append(retry)
                continue
            }
            throw StartWorkFailure(step, message, sessionID: sessionID)
        }
    }

    /// Step 9: the known error this is, if any. A branch checked out
    /// elsewhere is detached here, before the retry.
    func retryFor(step: String, message: String, sessionID: String?, plan: Plan, used: [Retry]) async -> Retry? {
        if step == "launch_agent", message.contains("no registered worktree"), sessionID != nil {
            return used.contains(.missingWorktree) ? nil : .missingWorktree
        }
        if step == "git_worktree_add", !used.contains(.branchCheckedOut),
           let path = Self.checkedOutPath(in: message),
           await detachIfClean(path: path, branch: plan.names.branch, excluding: plan.names.worktreePath) {
            return .branchCheckedOut
        }
        if sessionID != nil, !used.contains(.partialSession),
           Self.resumableSteps.contains(step)
            || (step == "launch_agent" && message.contains("could not read session")) {
            return .partialSession
        }
        return nil
    }

    /// The worktree git names in "already checked out at '…'" (older git)
    /// or "already used by worktree at '…'".
    static func checkedOutPath(in message: String) -> String? {
        for marker in ["is already checked out at '", "is already used by worktree at '"] {
            guard let start = message.range(of: marker) else { continue }
            let rest = message[start.upperBound...]
            guard let end = rest.firstIndex(of: "'") else { continue }
            let path = String(rest[..<end])
            if !path.isEmpty { return path }
        }
        return nil
    }

    /// Detach `branch` from the worktree at `path`, only when that worktree
    /// is clean and its HEAD is origin's `branch`: nothing there is lost.
    func detachIfClean(path: String, branch: String, excluding own: String) async -> Bool {
        guard path != own,
              case .success(let status) = await io.git(["status", "--porcelain"], path),
              status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              case .success(let head) = await io.git(["rev-parse", "HEAD"], path),
              case .success(let remote) = await io.git(["rev-parse", "refs/remotes/origin/\(branch)"], path),
              head.trimmingCharacters(in: .whitespacesAndNewlines) == remote.trimmingCharacters(in: .whitespacesAndNewlines),
              case .success = await io.git(["switch", "--detach"], path)
        else { return false }
        CrowLog.automation("start-work: detached \(branch) in \(path) (clean, matches origin)")
        return true
    }

    /// The last line of `setup.sh`'s stdout that is a JSON object with a
    /// `status`.
    static func parseSetupResult(_ stdout: String) -> [String: JSONValue]? {
        for line in stdout.split(whereSeparator: \.isNewline).reversed() {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("{"), let data = text.data(using: .utf8),
                  let value = try? JSONDecoder().decode(JSONValue.self, from: data),
                  case .object(let object) = value, object["status"] != nil else { continue }
            return object
        }
        return nil
    }

    /// The retries `setup.sh` made itself, from its result.
    static func scriptRetries(_ result: [String: JSONValue]) -> [Retry] {
        guard case .array(let names)? = result["retries"] else { return [] }
        return names.compactMap { $0.stringValue.flatMap(Retry.init(rawValue:)) }
    }

    /// What `setup.sh` couldn't do without failing, such as assigning the
    /// ticket, as one line for a log or a notification. Nil when all went well.
    public static func warningText(_ result: [String: JSONValue]) -> String? {
        guard case .array(let warnings)? = result["warnings"] else { return nil }
        let texts = warnings.compactMap(\.stringValue)
        return texts.isEmpty ? nil : texts.joined(separator: "; ")
    }

    static func errorJSON(_ failure: StartWorkFailure, retries: [Retry]) -> [String: JSONValue] {
        var partial: [String: JSONValue] = [:]
        if let id = failure.sessionID { partial["session_id"] = .string(id) }
        if let workspace = failure.workspace { partial["workspace"] = .string(workspace) }
        return [
            "status": .string("error"),
            "step": .string(failure.step),
            "message": .string(failure.message),
            "partial": .object(partial),
            "retries": .array(retries.map { .string($0.rawValue) }),
        ]
    }
}
