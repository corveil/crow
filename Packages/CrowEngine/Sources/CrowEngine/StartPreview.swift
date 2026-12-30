import CrowCore
import CrowIPC
import Foundation

/// What New's box says a pasted link is, before Start is pressed (crow#1988):
/// an issue or a pull request, its title, the workspace it would be set up in,
/// whether it is the operator's own, and the session that already has it.
///
/// Read only: nothing is created, cloned or written. The start itself
/// (`work-on-issue`, `start-review`, `spawn-child`) makes its own checks, so a
/// wrong guess here costs a sentence, never a session.
public struct StartPreview: Sendable {
    public enum Kind: String, Sendable {
        case issue
        case pullRequest = "pull_request"
        /// A URL Crow can't start from. ``Answer/problem`` says so.
        case unsupported
    }

    /// The issue or PR behind the link, as the tracker gives it.
    public struct Item: Equatable, Sendable {
        public var title: String
        public var author: String?
        /// `open` or `closed`; nil when the tracker didn't say.
        public var state: String?
        public var isPullRequest: Bool

        public init(title: String, author: String? = nil, state: String? = nil, isPullRequest: Bool = false) {
            self.title = title
            self.author = author
            self.state = state
            self.isPullRequest = isPullRequest
        }
    }

    /// What it reads outside crowd, injected so tests use fixtures (ADR 0012).
    public struct IO: Sendable {
        public var item: @Sendable (_ ticket: StartWorkTicket) async -> Result<Item, StartWorkIOError>
        /// The signed-in GitHub login; nil when unreadable.
        public var login: @Sendable () async -> String?
        public var listClones: @Sendable (_ workspaceDir: String) -> [StartWorkClone]

        public init(
            item: @escaping @Sendable (StartWorkTicket) async -> Result<Item, StartWorkIOError>,
            login: @escaping @Sendable () async -> String?,
            listClones: @escaping @Sendable (String) -> [StartWorkClone]
        ) {
            self.item = item
            self.login = login
            self.listClones = listClones
        }

        /// `gh api` for GitHub, whose issues endpoint also serves pull
        /// requests, and `start-work`'s own reads for GitLab and Jira.
        public static func live(startWork: StartWorkIO) -> IO {
            IO(
                item: { ticket in
                    guard ticket.provider == .github else {
                        return await startWork.fetchIssue(ticket, false).map {
                            Item(title: $0.title, author: $0.author, isPullRequest: $0.isPullRequest)
                        }
                    }
                    return await StartWorkProcess.output(
                        ["gh", "api", "repos/\(ticket.repoSlug)/issues/\(ticket.number)"],
                        cwd: NSTemporaryDirectory()
                    ).flatMap(Self.parseGitHubItem)
                },
                login: {
                    await startWork.signedInLogin(StartWorkCodeRepo(provider: .github, host: "github.com", slug: ""))
                },
                listClones: { StartWorkCloneScan.scan($0) })
        }

        static func parseGitHubItem(_ text: String) -> Result<Item, StartWorkIOError> {
            guard let json = StartWork.jsonObject(text), let title = json["title"] as? String else {
                return .failure(StartWorkIOError("unreadable response"))
            }
            return .success(Item(
                title: title, author: (json["user"] as? [String: Any])?["login"] as? String,
                state: json["state"] as? String, isPullRequest: json["pull_request"] != nil))
        }
    }

    /// The live session that already has the link.
    public struct Holder: Equatable, Sendable {
        public var id: UUID
        public var name: String
        public var kind: SessionKind
    }

    public struct Answer: Equatable, Sendable {
        public var url: String
        public var kind: Kind
        public var repo: String?
        public var number: Int?
        public var title: String?
        public var author: String?
        public var state: String?
        /// Whether the PR's author is the signed-in user; nil when unknown,
        /// and for an issue.
        public var mine: Bool?
        /// Whether Crow reviews the operator's own PRs in this repo.
        public var selfReview = false
        public var workspace: String?
        /// The repo has no clone here, and Start would make one.
        public var clones = false
        public var holder: Holder?
        /// Why Start would do nothing with the link, or what couldn't be read.
        public var problem: String?

        public var json: [String: JSONValue] {
            func text(_ value: String?) -> JSONValue { value.map { .string($0) } ?? .null }
            return [
                "url": .string(url), "kind": .string(kind.rawValue), "repo": text(repo),
                "number": number.map { .int($0) } ?? .null, "title": text(title), "author": text(author),
                "state": text(state), "mine": mine.map { .bool($0) } ?? .null, "self_review": .bool(selfReview),
                "workspace": text(workspace), "clones_repo": .bool(clones),
                "session": holder.map {
                    .object([
                        "id": .string($0.id.uuidString), "name": .string($0.name), "kind": .string($0.kind.rawValue),
                    ])
                } ?? .null,
                "problem": text(problem),
            ]
        }
    }

    public let devRoot: String
    public let config: AppConfig
    public let io: IO

    public init(devRoot: String, config: AppConfig, io: IO) {
        self.devRoot = devRoot.hasSuffix("/") ? String(devRoot.dropLast()) : devRoot
        self.config = config
        self.io = io
    }

    public func run(url raw: String, sessions: [Session], links: [UUID: [SessionLink]]) async -> Answer {
        if let pr = try? MCPSpawnURL.parse(raw.trimmingCharacters(in: .whitespacesAndNewlines), expecting: .pullRequest) {
            return await pullRequest(pr, sessions: sessions, links: links)
        }
        let hosts = Set(config.workspaces.compactMap { $0.host?.lowercased() }.filter { !$0.isEmpty })
        do {
            return await issue(
                try StartWork.parseTicketURL(raw, gitLabHosts: hosts), sessions: sessions, links: links)
        } catch let failure as StartWorkFailure {
            return Answer(url: raw, kind: .unsupported, problem: failure.message)
        } catch {
            return Answer(url: raw, kind: .unsupported, problem: error.localizedDescription)
        }
    }

    private func pullRequest(
        _ pr: MCPSpawnURL, sessions: [Session], links: [UUID: [SessionLink]]
    ) async -> Answer {
        let parts = pr.repo.split(separator: "/").map(String.init)
        let ticket = StartWorkTicket(
            provider: .github, host: "github.com", namespace: parts[0], repo: parts[1], number: pr.number,
            url: pr.canonical)
        var answer = Answer(url: pr.canonical, kind: .pullRequest, repo: pr.repo, number: pr.number)
        answer.selfReview = config.selfReviews(repoSlug: pr.repo)
        if let key = ChildSpawn.prKey(pr.canonical) {
            answer.holder = ChildSpawn.holder(ofPR: key, sessions: sessions, links: links)
                .map { Holder(id: $0.id, name: $0.name, kind: $0.kind) }
        }
        place(ticket, in: &answer)
        // A review clones for itself, so only Work on it needs the repo here,
        // and its own refusal says when it isn't.
        answer.clones = false
        answer.problem = nil
        let item = Task { await io.item(ticket) }
        let login = await io.login()
        switch await item.value {
        case .failure(let error):
            answer.problem = "Couldn't read the pull request: \(error.description.prefix(200))"
        case .success(let read):
            read.fill(&answer)
            if let login, let author = read.author {
                answer.mine = author.caseInsensitiveCompare(login) == .orderedSame
            }
            if read.state == "closed" { answer.problem = "This pull request is closed." }
        }
        return answer
    }

    private func issue(
        _ parsed: StartWorkTicket, sessions: [Session], links: [UUID: [SessionLink]]
    ) async -> Answer {
        var ticket = parsed
        var answer = Answer(url: parsed.url, kind: .issue, number: parsed.number)
        if parsed.provider != .jira { answer.repo = parsed.repoSlug }
        if let placed = place(parsed, in: &answer) { ticket = placed }
        answer.url = ticket.url
        let key = Self.ticketKey(ticket.url)
        answer.holder = sessions.first { session in
            guard ChildSpawn.isLive(session) else { return false }
            return session.effectiveTicketURL(from: links[session.id] ?? []).map(Self.ticketKey) == key
        }.map { Holder(id: $0.id, name: $0.name, kind: $0.kind) }
        if ticket.provider == .jira, answer.workspace == nil { return answer }
        switch await io.item(ticket) {
        case .failure(let error):
            answer.problem = answer.problem ?? "Couldn't read the ticket: \(error.description.prefix(200))"
        case .success(let read):
            read.fill(&answer)
            if read.isPullRequest {
                // GitHub redirects /issues/N to the pull request N is, and
                // `start-work` refuses it.
                answer.kind = .unsupported
                answer.problem = "This link is a pull request. Paste its /pull/ link."
            }
        }
        return answer
    }

    /// The workspace `start-work` would use, as its step 2 finds it. Returns
    /// the ticket with a bare Jira key's URL filled in.
    @discardableResult
    private func place(_ ticket: StartWorkTicket, in answer: inout Answer) -> StartWorkTicket? {
        var clones: [UUID: [StartWorkClone]] = [:]
        for workspace in config.workspaces {
            clones[workspace.id] = io.listClones("\(devRoot)/\(workspace.name)")
        }
        do {
            switch try StartWorkPlacement.locate(ticket: ticket, config: config, devRoot: devRoot, clones: clones) {
            case .placed(let placement):
                answer.workspace = placement.workspace.name
                return placement.ticket
            case .noClone(let failure):
                // A clone under the repo's old name is found at the start; here
                // the claimant is the likely answer.
                if ticket.provider == .github,
                   let claimant = StartWorkPlacement.onlyClaimant(ofGitHubRepo: ticket.repoSlug, config: config) {
                    answer.workspace = claimant.name
                    answer.clones = true
                } else {
                    answer.problem = failure.message
                }
            }
        } catch let failure as StartWorkFailure {
            answer.problem = failure.message
        } catch {
            answer.problem = error.localizedDescription
        }
        return nil
    }

    /// Two spellings of one ticket link compare equal: case, a trailing slash,
    /// a query and a fragment don't count.
    static func ticketKey(_ url: String) -> String {
        let bare = url.prefix { $0 != "?" && $0 != "#" }.lowercased()
        return bare.hasSuffix("/") ? String(bare.dropLast()) : bare
    }
}

private extension StartPreview.Item {
    func fill(_ answer: inout StartPreview.Answer) {
        answer.title = title
        answer.author = author
        answer.state = state
    }
}

// MARK: - What New may offer

/// The agents New offers and what each takes (crow#1988): the ones with an SDK
/// runtime, whether this host can start each as a session or a Manager, on which
/// runtime, and the models, effort levels and modes the SDK runtime has for it.
public enum StartOptions {
    public static let agents: [AgentKind] = [.claudeCode, .codex, .openCode, .grok, .antigravity]

    /// Claude Code takes these names whatever its version, so they stand in
    /// until a runner has reported the real list. A model that turns out not to
    /// take an effort or auto mode falls back in the runner.
    static let claudeAliases = ["opus", "sonnet", "haiku"].map {
        AgentModelInfo(
            value: $0, displayName: $0.capitalized,
            supportedEffortLevels: $0 == "haiku" ? [] : AgentComposerOptions.effortLevels(for: .claudeCode),
            supportsAutoMode: $0 != "haiku")
    }

    /// One agent's row. `host` is this host's SDK runtime check. A Manager's
    /// modes and the one it starts in come apart from a session's, since an
    /// OpenCode Manager may run without asking by the operator's choice
    /// (crow#2039).
    public static func row(
        _ agent: AgentKind, name: String, available: Bool, config: AppConfig, host: AgentRuntimeStatus?,
        catalog: AgentRuntimeCatalog?
    ) -> JSONValue {
        func runtime(_ kind: SessionKind) -> AgentRuntime {
            (try? config.sdkRuntime.newSessionRuntime(requested: nil, kind: kind, agent: agent, host: host)) ?? .terminal
        }
        // Why a session of this agent can't use the SDK runtime here, which a
        // session without a ticket needs.
        var problem: String?
        do {
            _ = try config.sdkRuntime.newSessionRuntime(requested: .sdk, kind: .work, agent: agent, host: host)
        } catch { problem = error.localizedDescription }
        func modes(withoutAsking: Bool) -> JSONValue {
            .array(AgentStartChoice.startModes(for: agent, withoutAsking: withoutAsking).map { mode in
                .object([
                    "value": .string(mode),
                    "label": .string(AgentComposerOptions.label(forMode: mode)),
                    "description": .string(AgentComposerOptions.description(forMode: mode, agent: agent)),
                ])
            })
        }
        let managerWithoutAsking = config.sdkRuntime.runsWithoutAsking(agent: agent, kind: .manager)
        let managerMode = AgentRuntimePermissionMode.effective(
            AgentRuntimePermissionMode.initial(
                for: .manager, coderViewAutoPermissionMode: config.coderViewAutoPermissionMode,
                managerAutoPermissionMode: config.managerAutoPermissionMode, withoutAsking: managerWithoutAsking),
            for: agent, withoutAsking: managerWithoutAsking)
        let models = (catalog?.models ?? []).isEmpty && agent == .claudeCode ? claudeAliases : catalog?.models ?? []
        return .object([
            "kind": .string(agent.rawValue),
            "name": .string(name),
            "available": .bool(available),
            "work_runtime": .string(runtime(.work).rawValue),
            "manager_runtime": .string(runtime(.manager).rawValue),
            "review_runtime": .string(runtime(.review).rawValue),
            "sdk_problem": problem.map { .string($0) } ?? .null,
            "models": .array(models.map(\.json)),
            "effort_levels": .array(AgentComposerOptions.effortLevels(for: agent).map { .string($0) }),
            "permission_modes": modes(withoutAsking: false),
            "manager_permission_modes": modes(withoutAsking: managerWithoutAsking),
            "manager_permission_mode": .string(managerMode),
        ])
    }

    /// The kind and mode each start gets when New leaves them at the default.
    @MainActor
    public static func defaults(appState: AppState, config: AppConfig) -> JSONValue {
        func entry(_ kind: SessionKind) -> JSONValue {
            .object([
                "agent": .string(appState.agentKind(for: kind).rawValue),
                "permission_mode": .string(AgentRuntimePermissionMode.initial(
                    for: kind, coderViewAutoPermissionMode: config.coderViewAutoPermissionMode,
                    reviewAutoPermissionMode: config.reviewAutoPermissionMode,
                    managerAutoPermissionMode: config.managerAutoPermissionMode)),
            ])
        }
        return .object(["work": entry(.work), "manager": entry(.manager), "review": entry(.review)])
    }
}
