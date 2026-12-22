import Foundation

/// A workspace folder configuration.
///
/// Each workspace maps to a directory under the dev root (e.g., `~/Dev/MyOrg`).
/// The `provider` field determines which forge is used (GitHub or GitLab),
/// and `cli` stores the corresponding CLI tool name for backward compatibility.
/// Prefer `derivedCLI` in new code — it's always consistent with `provider`.
public struct WorkspaceInfo: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var name: String
    public var provider: String       // "github" or "gitlab"
    public var cli: String            // "gh" or "glab" — kept for config file compat
    public var host: String?          // GitLab host (e.g., "gitlab.example.com")
    public var alwaysInclude: [String] // repos to always list in prompt table
    public var autoReviewRepos: [String] // repos where review requests auto-create a review session
    public var excludeReviewRepos: [String] // repos whose review requests are hidden from the review board
    /// Repos whose `crow:merge` PRs may merge **without a review** (CROW-1763).
    ///
    /// Only consulted by the direct-merge fallback (#888), i.e. for a repo with
    /// GitHub's "Allow auto-merge" off. There Crow normally requires
    /// `reviewDecision == "APPROVED"`, which a repo nobody reviews never
    /// reaches. A listed repo also accepts an empty `reviewDecision` (no review
    /// required), and nothing else is relaxed: `CHANGES_REQUESTED` and
    /// `REVIEW_REQUIRED` still refuse, and the label, trailer, `CLEAN`,
    /// `MERGEABLE` and green-checks gates all stay. Same `owner/repo` glob
    /// syntax as ``autoReviewRepos``, matched against the PR's base repo.
    /// Empty (the default, and what an older config decodes to) changes nothing.
    public var mergeWithoutReviewRepos: [String]
    /// Repos whose PRs, when the `gh` viewer wrote them, a Crow review may
    /// review **itself** (CROW-1766).
    ///
    /// GitHub refuses `--approve` and `--request-changes` from a PR's own
    /// author, so a review of your own PR had no way to post its verdict.
    /// For a listed repo, `crow review post --self-review` posts the body as a
    /// comment review and records the verdict as a `crow/review` commit status
    /// on the head SHA the review read: `success` for Approve, `failure` for
    /// Request Changes. Same `owner/repo` glob syntax as ``autoReviewRepos``,
    /// matched against the PR's base repo. Empty (the default, and what an
    /// older config decodes to) changes nothing: a review of your own PR still
    /// can't post.
    public var selfReviewRepos: [String]
    /// Repos whose work sessions default to **full-send** (crow#1817).
    ///
    /// Read only while the `session.autonomy` trial flag is on for a session,
    /// and only for a session with no ticket and no mode of its own: such a
    /// session is full-stop (Crow never merges its PR) unless its repo is
    /// listed here, in which case it is full-send (Crow adds `crow:merge` once
    /// the PR is ready for review, and merges it once the merge gate passes).
    /// Same `owner/repo` glob syntax as ``mergeWithoutReviewRepos``, matched
    /// against the session's PR repo (or, before it has a PR, its worktree's
    /// repo name). Empty (the default, and what an older config decodes to)
    /// leaves every ticketless session full-stop.
    public var fullSendRepos: [String]
    /// Review a PR with an agent from the other model family (crow#1816).
    ///
    /// When on, a review of a PR whose owning local work session runs Claude
    /// Code is run by Codex, and one whose session runs Codex by Claude Code,
    /// so the reviewer is never the model family that wrote the code. A PR with
    /// no local work session, or whose session runs another agent, gets the
    /// configured review agent (`agentsByKind.review`, else the default) as
    /// before. Resolved for the owning work session's workspace, the same way
    /// its gateway is: the worktree path first, then the repo slug. Off (the
    /// default, and what an older config decodes to) changes nothing.
    public var crossModelReview: Bool
    /// Hold `crow:merge` in Crow for this workspace's ``selfReviewRepos``
    /// until the merge gate passes, whatever GitHub's `autoMergeAllowed` says
    /// (crow#1896).
    ///
    /// Without it, a repo that reports auto-merge allowed gets
    /// `gh pr merge --auto`, which merges at once when nothing is required, so
    /// a PR can merge before its `crow/review` finishes. With it, the watcher
    /// never arms auto-merge there: it merges the head the gate checked. Off
    /// (the default, and what an older config decodes to) changes nothing.
    public var holdMergeForSelfReview: Bool
    public var customInstructions: String? // free-text instructions appended to session prompts
    /// Standing guidance for this workspace's **review** sessions (CROW-1340),
    /// rendered into the `crow-review-pr` brief as a `Workspace Review
    /// Instructions` section by ``ReviewWorkspaceInstructions``.
    ///
    /// Deliberately separate from ``customInstructions``: implementation guidance
    /// ("always add tests", branch naming) rarely suits a reviewer, so neither
    /// field ever reaches the other's sessions. `nil` (or blank) renders nothing,
    /// so the review prompt is byte-identical to a workspace that never set it.
    public var reviewInstructions: String?
    /// Which `crow-review-pr` finding severities force `gh pr review
    /// --request-changes` for this workspace (CROW-963).
    ///
    /// `nil` — the unset state — means Crow's default, ``ReviewSeverity/defaultBlocking``
    /// (`red` + `yellow`), **not** "nothing blocks". An install that never touches
    /// this setting must see exactly today's behaviour, so `--clear-…` removes the
    /// key rather than storing an empty list. An explicitly empty list is rejected
    /// at every write boundary (CLI, RPC, web): a workspace where nothing gates the
    /// verdict approves every review, and with `autoMergeWatcherEnabled` on, merges
    /// it too. Decoding stays lenient — see `init(from:)`.
    ///
    /// **Advisory only.** The review agent runs `gh pr review` itself; Crow never
    /// sees the call and cannot validate the posted verdict against this policy.
    /// The field configures a prompt, not a gate.
    public var reviewBlockingSeverities: [ReviewSeverity]?
    /// Whether Crow caps the review rounds it starts by itself on a PR in this
    /// workspace's repos (crow#1894). Off by default, also for a config that
    /// already sets a number below: the number is kept and takes effect when
    /// this is turned on.
    public var reviewRoundBudgetEnabled: Bool
    /// How many review rounds Crow starts by itself on a PR in this
    /// workspace's repos (crow#1885), when ``reviewRoundBudgetEnabled``. `nil` means Crow's default,
    /// ``ReviewRoundBudget/standardBudget``. Resolved by repo slug, like
    /// ``reviewBlockingSeverities``, into ``reviewRoundLimits``. Writes accept
    /// ``ReviewRoundBudget/configurableRange`` only, and clearing removes the
    /// key rather than storing null.
    public var reviewRoundBudget: Int?
    /// The budget for this workspace's PRs that carry `crow:high-risk`
    /// (crow#1885). `nil` means Crow's default,
    /// ``ReviewRoundBudget/highRiskBudget``. Never in force below the
    /// effective ``reviewRoundBudget`` (``ReviewRoundBudget/Limits``).
    public var reviewHighRiskRoundBudget: Int?
    /// Optional AI gateway. When set, `claude` launches into this workspace
    /// inherit `ANTHROPIC_BASE_URL`/`ANTHROPIC_CUSTOM_HEADERS` derived from it;
    /// when nil, those env vars are explicitly unset so a global `~/.zshrc`
    /// export doesn't leak in (CROW-402). Does not apply to the Manager session,
    /// which has its own `AppConfig.managerGateway`.
    public var gateway: WorkspaceGateway?

    /// Where this workspace's **tasks/tickets** live, independent of `provider`
    /// (which is the **code/PR** host). `nil` means "follow the code provider"
    /// — so existing GitHub-code workspaces keep using GitHub issues, unchanged.
    /// Set to `"jira"` to pull tickets from Jira while code/PRs stay on GitHub
    /// (ADR 0005 cross-backend pairing). See `derivedTaskProvider`.
    public var taskProvider: String?  // "github" | "gitlab" | "jira" | nil
    /// Jira project key (e.g. "PROPS") — default project for created tickets and
    /// scoping. Only meaningful when `taskProvider == "jira"`.
    public var jiraProjectKey: String?
    /// JQL for this workspace's "my open tickets" board query. Only meaningful
    /// when `taskProvider == "jira"`; falls back to a sensible default when nil.
    public var jiraJQL: String?
    /// Atlassian site host (e.g. "acme.atlassian.net") used to build user-facing
    /// `…/browse/KEY` URLs. Only meaningful when `taskProvider == "jira"`.
    public var jiraSite: String?
    /// Per-workspace override of the Crow→Jira status-name map. Keys are
    /// ``TicketStatus`` raw values for the pipeline statuses ("Backlog", "Ready",
    /// "In Progress", "In Review", "Done"); values are the concrete Jira workflow
    /// status names for this project. A missing/blank entry falls back to
    /// ``JiraTaskBackend.defaultJiraStatusName(for:)``. Only meaningful when
    /// `taskProvider == "jira"`. See #523.
    public var jiraStatusMap: [String: String]?
    /// Extra environment variables exported into every agent launched in this
    /// workspace, as a plain `KEY: VALUE` map.
    ///
    /// This field was consumed before it was modeled: `skills/crow-workspace/setup.sh`
    /// reads `.workspaces[].sessionEnv` out of `config.json` with `jq`, and the
    /// skill documents it as a peer of `gateway` / `customInstructions`. But
    /// `encode(to:)` is synthesized from ``CodingKeys``, so while the key was
    /// absent from that list *every* config save silently deleted a hand-authored
    /// block — and the `jq` read then returned empty with no error (CROW-809).
    /// Modeling it is what makes the round-trip lossless.
    ///
    /// Unlike ``gateway`` this is not treated as a credential: it is not stripped
    /// by `SettingsSecrets`, so don't put tokens here — use a gateway header.
    public var sessionEnv: [String: String]?

    /// Opt this workspace's coding-session transcripts in to Corveil upload
    /// (CROW-1066; sole opt-in since CROW-1070). A per-workspace checkbox in
    /// Settings → Workspaces that **reuses this workspace's own `gateway`** for
    /// both the upload destination (`{gateway.baseURL}/api/crow-sessions/…`) and
    /// the credential (its `x-citadel-api-key`), so the operator never re-enters a
    /// Corveil key or host. `LogSyncCollector` uploads a session iff this flag is
    /// set **and** the workspace has a gateway to reuse — there is no separate
    /// master switch.
    ///
    /// The reuse is what makes browser-flippability safe: the destination +
    /// credential come only from the **local-only** `gateway` (never readable or
    /// authorable from the web, and never from any browser-writable field),
    /// so a remote peer ticking this box can at most turn one workspace's upload
    /// on/off, to the operator's own Corveil, with a credential it can neither see
    /// nor change. Default `false`.
    public var uploadSessionLogs: Bool

    /// This workspace's override of ``AutoRespondSettings/prUpdateStrategy``
    /// (CROW-1544): how its BEHIND or CONFLICTING PRs are brought up to date.
    /// `nil` inherits the global setting. Decoded leniently, so an unknown value
    /// reads as unset rather than making `config.json` undecodable.
    public var prUpdateStrategy: PRUpdateStrategy?

    /// The CLI tool name derived from the current `provider` value.
    /// Unlike `cli` (which may be stale from an old config file), this is always correct.
    public var derivedCLI: String {
        provider == "github" ? "gh" : "glab"
    }

    /// The effective task-provider string: the explicit `taskProvider` when set,
    /// otherwise the code `provider` (so existing workspaces are unchanged).
    public var derivedTaskProvider: String {
        taskProvider ?? provider
    }

    /// The severities that gate this workspace's review verdicts, resolving the
    /// unset state to Crow's default rather than to "nothing blocks" (CROW-963).
    public var effectiveReviewBlockingSeverities: [ReviewSeverity] {
        reviewBlockingSeverities ?? ReviewSeverity.defaultBlocking
    }

    /// The review round budgets in force for this workspace's PRs (crow#1885):
    /// its own where set, Crow's defaults where not. Nil while
    /// ``reviewRoundBudgetEnabled`` is off: no budget (crow#1894).
    public var reviewRoundLimits: ReviewRoundBudget.Limits? {
        guard reviewRoundBudgetEnabled else { return nil }
        return ReviewRoundBudget.Limits(standard: reviewRoundBudget, highRisk: reviewHighRiskRoundBudget)
    }

    public init(
        id: UUID = UUID(),
        name: String,
        provider: String = "github",
        cli: String = "gh",
        host: String? = nil,
        alwaysInclude: [String] = [],
        autoReviewRepos: [String] = [],
        excludeReviewRepos: [String] = [],
        mergeWithoutReviewRepos: [String] = [],
        selfReviewRepos: [String] = [],
        fullSendRepos: [String] = [],
        crossModelReview: Bool = false,
        holdMergeForSelfReview: Bool = false,
        customInstructions: String? = nil,
        reviewInstructions: String? = nil,
        reviewBlockingSeverities: [ReviewSeverity]? = nil,
        reviewRoundBudgetEnabled: Bool = false,
        reviewRoundBudget: Int? = nil,
        reviewHighRiskRoundBudget: Int? = nil,
        taskProvider: String? = nil,
        jiraProjectKey: String? = nil,
        jiraJQL: String? = nil,
        jiraSite: String? = nil,
        jiraStatusMap: [String: String]? = nil,
        sessionEnv: [String: String]? = nil,
        uploadSessionLogs: Bool = false,
        gateway: WorkspaceGateway? = nil,
        prUpdateStrategy: PRUpdateStrategy? = nil
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.cli = cli
        self.host = host
        self.alwaysInclude = alwaysInclude
        self.autoReviewRepos = autoReviewRepos
        self.excludeReviewRepos = excludeReviewRepos
        self.mergeWithoutReviewRepos = mergeWithoutReviewRepos
        self.selfReviewRepos = selfReviewRepos
        self.fullSendRepos = fullSendRepos
        self.crossModelReview = crossModelReview
        self.holdMergeForSelfReview = holdMergeForSelfReview
        self.customInstructions = customInstructions
        self.reviewInstructions = reviewInstructions
        self.reviewBlockingSeverities = reviewBlockingSeverities.map(ReviewSeverity.canonicalize)
        self.reviewRoundBudgetEnabled = reviewRoundBudgetEnabled
        self.reviewRoundBudget = reviewRoundBudget
        self.reviewHighRiskRoundBudget = reviewHighRiskRoundBudget
        self.taskProvider = taskProvider
        self.jiraProjectKey = jiraProjectKey
        self.jiraJQL = jiraJQL
        self.jiraSite = jiraSite
        self.jiraStatusMap = jiraStatusMap
        self.sessionEnv = sessionEnv
        self.uploadSessionLogs = uploadSessionLogs
        self.gateway = gateway
        self.prUpdateStrategy = prUpdateStrategy
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        provider = try container.decode(String.self, forKey: .provider)
        cli = try container.decode(String.self, forKey: .cli)
        host = try container.decodeIfPresent(String.self, forKey: .host)
        alwaysInclude = try container.decodeIfPresent([String].self, forKey: .alwaysInclude) ?? []
        autoReviewRepos = try container.decodeIfPresent([String].self, forKey: .autoReviewRepos) ?? []
        excludeReviewRepos = try container.decodeIfPresent([String].self, forKey: .excludeReviewRepos) ?? []
        // Absent in every config written before CROW-1763: decodes to empty, so
        // the direct-merge fallback keeps requiring an approval.
        mergeWithoutReviewRepos =
            try container.decodeIfPresent([String].self, forKey: .mergeWithoutReviewRepos) ?? []
        // Absent in every config written before CROW-1766: no repo self-reviews.
        selfReviewRepos = try container.decodeIfPresent([String].self, forKey: .selfReviewRepos) ?? []
        // Absent in every config written before crow#1817: no repo defaults to
        // full-send. `try?`: a wrong-typed value reads as empty, the safe side.
        fullSendRepos = (try? container.decodeIfPresent([String].self, forKey: .fullSendRepos)) ?? []
        // Absent in every config written before crow#1816: the configured
        // review agent reviews every PR. `try?`: a wrong-typed value reads as
        // off rather than failing the whole config.
        crossModelReview = (try? container.decodeIfPresent(Bool.self, forKey: .crossModelReview)) ?? false
        // Absent in every config written before crow#1896: off. A wrong-typed
        // value reads as off too.
        holdMergeForSelfReview =
            (try? container.decodeIfPresent(Bool.self, forKey: .holdMergeForSelfReview)) ?? false
        customInstructions = try container.decodeIfPresent(String.self, forKey: .customInstructions)
        // Blank → nil: the web form saves an emptied textarea as `""`, and that
        // must mean "unset", not "render an empty section" (CROW-1340).
        reviewInstructions = try container.decodeIfPresent(String.self, forKey: .reviewInstructions)
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        // Decoded as `[String]`, never as `[ReviewSeverity]` (CROW-963). A direct
        // enum decode throws on an unrecognized value, and a throwing
        // `WorkspaceInfo` decode makes `ConfigStore.loadConfig` return nil — at
        // which point every writer's `?? AppConfig()` fallback rewrites
        // config.json with defaults, taking every workspace, job and gateway with
        // it. So: drop unknown values, canonicalize, and treat an empty result as
        // unset (the default set). Rejecting an empty list is the *write* path's
        // job — a hand-edited config must still load.
        reviewBlockingSeverities = try container
            .decodeIfPresent([String].self, forKey: .reviewBlockingSeverities)
            .map { raw in
                ReviewSeverity.canonicalize(raw.compactMap {
                    ReviewSeverity(rawValue: $0.trimmingCharacters(in: .whitespaces).lowercased())
                })
            }
            .flatMap { $0.isEmpty ? nil : $0 }
        // Absent in every config written before crow#1894: off, whatever
        // numbers the workspace set. A wrong-typed value reads as off too.
        reviewRoundBudgetEnabled =
            (try? container.decodeIfPresent(Bool.self, forKey: .reviewRoundBudgetEnabled)) ?? false
        // Absent in every config written before crow#1885: Crow's default
        // budgets. `try?` and the range check: a wrong-typed or out-of-range
        // value (a hand edit) reads as unset rather than failing the whole
        // config, the same reason `reviewBlockingSeverities` decodes leniently.
        reviewRoundBudget = Self.decodeRoundBudget(container, .reviewRoundBudget)
        reviewHighRiskRoundBudget = Self.decodeRoundBudget(container, .reviewHighRiskRoundBudget)
        taskProvider = try container.decodeIfPresent(String.self, forKey: .taskProvider)
        // CROW-1068: the `corveil` task provider was removed with `CorveilTaskBackend`
        // (the Corveil Tasks API it wrapped was retired, corveil/corveil#2440). A
        // legacy config still carrying it decodes to nil ("follow the code provider")
        // rather than a now-unmatched value that would silently blank the workspace's
        // board — the poll only recognizes github/gitlab/jira. The write path
        // (`WorkspaceRPC.decodeTaskProvider`) already rejects it, so this is the only
        // way an old value survives, and it's normalized on the next save.
        if taskProvider == "corveil" { taskProvider = nil }
        jiraProjectKey = try container.decodeIfPresent(String.self, forKey: .jiraProjectKey)
        jiraJQL = try container.decodeIfPresent(String.self, forKey: .jiraJQL)
        jiraSite = try container.decodeIfPresent(String.self, forKey: .jiraSite)
        jiraStatusMap = try container.decodeIfPresent([String: String].self, forKey: .jiraStatusMap)
        sessionEnv = try container.decodeIfPresent([String: String].self, forKey: .sessionEnv)
        // Decode-tolerant (CROW-1066): an older config lacking the key opts out.
        uploadSessionLogs = try container.decodeIfPresent(Bool.self, forKey: .uploadSessionLogs) ?? false
        gateway = try container.decodeIfPresent(WorkspaceGateway.self, forKey: .gateway)
        prUpdateStrategy = PRUpdateStrategy(
            lenient: try? container.decodeIfPresent(String.self, forKey: .prUpdateStrategy))
    }

    /// A round budget key, or nil when it is absent, not an integer, or
    /// outside ``ReviewRoundBudget/configurableRange``.
    private static func decodeRoundBudget(
        _ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys
    ) -> Int? {
        guard let value = (try? container.decodeIfPresent(Int.self, forKey: key)) ?? nil,
              ReviewRoundBudget.configurableRange.contains(value) else { return nil }
        return value
    }

    // `encode(to:)` is synthesized from this list, so a key missing here is a
    // key *deleted* from config.json on the next save — not merely one the app
    // ignores. That is how `sessionEnv` was being dropped (CROW-809).
    private enum CodingKeys: String, CodingKey {
        case id, name, provider, cli, host, alwaysInclude, autoReviewRepos, excludeReviewRepos, customInstructions
        case reviewInstructions, reviewBlockingSeverities, mergeWithoutReviewRepos, selfReviewRepos, crossModelReview
        case fullSendRepos, holdMergeForSelfReview
        case reviewRoundBudgetEnabled, reviewRoundBudget, reviewHighRiskRoundBudget
        case taskProvider, jiraProjectKey, jiraJQL, jiraSite, jiraStatusMap, sessionEnv, uploadSessionLogs, gateway
        case prUpdateStrategy
    }

    /// Legal `provider` values — the code/PR hosts.
    ///
    /// Derived from ``Provider`` rather than spelled out, so a new provider case
    /// lands in the CLI's `--provider` rejection message and the `workspace-*`
    /// RPC validation without a second edit. Task-only providers (Jira) have no
    /// git surface, so they're never a code provider.
    public static var validProviders: [String] {
        Provider.allCases.filter { !$0.isTaskOnly }.map(\.rawValue)
    }

    /// Legal `taskProvider` values — every ``Provider``. `nil` (the Settings
    /// dropdown's blank option) additionally means "follow the code provider".
    public static var validTaskProviders: [String] { Provider.allCases.map(\.rawValue) }

    /// Characters that are unsafe in directory names (workspace names become directory names).
    private static let unsafeCharacters = CharacterSet(charactersIn: "/:\0")

    /// Validate a workspace name, returning an error message or `nil` if valid.
    ///
    /// - Parameters:
    ///   - name: The trimmed workspace name to validate.
    ///   - existingNames: Names of other workspaces (for duplicate detection).
    /// - Returns: A human-readable error string, or `nil` if the name is valid.
    public static func validateName(_ name: String, existingNames: [String]) -> String? {
        if name.isEmpty {
            return "Name is required"
        }
        if name.unicodeScalars.contains(where: { unsafeCharacters.contains($0) }) {
            return "Name cannot contain /, :, or null characters"
        }
        // The name becomes a path component under devRoot; "." / ".." would
        // resolve outside the intended directory.
        if name == "." || name == ".." {
            return "Name cannot be “.” or “..”"
        }
        // Crow owns some dev-root directories that aren't workspaces. A workspace
        // folder of that name would collide with them on disk, and anything
        // deriving a workspace from a path would bind those sessions to it —
        // review sessions in particular (CROW-891).
        if DevRootLayout.isReservedWorkspaceName(name) {
            return "“\(name)” is reserved by Crow and cannot be a workspace name"
        }
        let lowercased = name.lowercased()
        if existingNames.contains(where: { $0.lowercased() == lowercased }) {
            return "A workspace with this name already exists"
        }
        return nil
    }
}
