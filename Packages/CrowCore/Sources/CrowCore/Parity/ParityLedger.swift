import Foundation

/// The checked-in CLI control-plane parity ledger (CROW-807, ADR 0016).
///
/// Crow's control plane exists three times over: the JSON-RPC methods `crowd`
/// registers, the `crow` verbs that call them, and the ``AppConfig`` fields both
/// mutate. Nothing in the compiler ties those together, so a capability can ship
/// as an RPC method plus a web control and quietly never grow a CLI path. This
/// ledger is the one place that states, per method and per config field, whether
/// a CLI path exists — and when it doesn't, *why*.
///
/// **It is not documentation; it is a gate.** Three checks keep it honest:
///
/// - `CrowCLITests/ParityGateTests` — every ``Coverage/cli(_:)`` path resolves
///   against `CrowCommand`'s subcommand tree, and ``configFields`` matches the
///   `Mirror` walk of `AppConfig` exactly, in both directions.
/// - `CrowDaemonTests/RPCLedgerParityTests` — ``rpcMethods`` matches
///   `CommandRouter.methodNames` for the live daemon+engine router pair.
/// - `scripts/check-cli-parity.sh` — the same RPC assertion by text, because
///   CrowDaemon is Darwin-only and cannot run in the Linux PR lane.
///
/// Adding a ``Coverage/noCLI(reason:)`` row is the review gate: the reason is a
/// required associated value, so an exemption cannot be added silently. Each
/// per-area parity ticket closes its gap by *deleting* rows from the exempt set.
///
/// ``Coverage/noCLI(reason:)`` is CROW-807's `KNOWN_UI_ONLY` allowlist, named for
/// what it asserts rather than what usually causes it — most exemptions are indeed
/// web-UI-only, but a few surfaces (the web-password hash) are readable nowhere.
public enum ParityLedger {

    // MARK: - Coverage

    /// Whether a surface is reachable from the `crow` CLI, or deliberately isn't.
    public enum Coverage: Sendable, Equatable {
        /// Reachable, via this full verb path — e.g. `"job add"`, `"web-password status"`.
        /// Leaf command names collide across groups (six commands are named `set`),
        /// so this is always the *full* path, never the leaf.
        case cli(String)

        /// Deliberately not reachable from the CLI. The reason is required and is
        /// checked for substance by `ParityGateTests`; state what drives the surface
        /// instead and, where one exists, the ticket that will close the gap.
        case noCLI(reason: String)

        public var cliPath: String? {
            if case .cli(let path) = self { return path }
            return nil
        }

        public var exemptionReason: String? {
            if case .noCLI(let reason) = self { return reason }
            return nil
        }
    }

    // MARK: - RPC methods

    /// Whether an RPC method is reachable through the MCP server (CROW-1004).
    ///
    /// The default is ``none`` and the factories below default to it, so a newly
    /// registered RPC is **not** exported unless somebody types the flag. That
    /// direction is the whole point: a method that quietly becomes a Grok-reachable
    /// tool is the failure this exists to prevent, and "forgot to add the flag"
    /// must fail closed.
    ///
    /// Reads and writes are separate cases (CROW-1491). `MCPLedgerExportTests`
    /// requires an `isWrite` row to use ``write(scope:)`` with a write scope and a
    /// read row to use ``read(scope:)`` with a read scope, so exporting a mutating
    /// method means typing `.write` here and naming a write scope in `MCPScope` —
    /// two deliberate edits a reviewer reads, not one flag copied from a neighbour.
    public enum MCPExposure: Sendable, Equatable {
        /// Not reachable from MCP.
        case none
        /// Readable by an MCP caller holding this scope.
        case read(scope: MCPScope)
        /// Callable by an MCP caller holding this scope, and the call changes
        /// Crow. ADR 0019's amendment allows these only under named write scopes.
        case write(scope: MCPScope)

        public var scope: MCPScope? {
            switch self {
            case .none: nil
            case .read(let scope), .write(let scope): scope
            }
        }

        public var isExported: Bool { scope != nil }

        /// True for ``write(scope:)``.
        public var isWrite: Bool {
            if case .write = self { return true }
            return false
        }
    }

    /// One registered JSON-RPC method.
    public struct RPCEntry: Sendable, Equatable {
        public let method: String
        /// `false` for pure queries; `true` for anything that mutates state or
        /// performs an action. Stated per row rather than inferred from a `get-`/
        /// `list-` prefix — a heuristic would wave through a future write named
        /// `get-something`.
        public let isWrite: Bool
        public let coverage: Coverage
        /// Whether the MCP server may read this method, and at what scope.
        public let mcp: MCPExposure

        public init(method: String, isWrite: Bool, coverage: Coverage, mcp: MCPExposure = .none) {
            self.method = method
            self.isWrite = isWrite
            self.coverage = coverage
            self.mcp = mcp
        }

        public static func read(
            _ method: String, cli path: String, mcp: MCPExposure = .none
        ) -> RPCEntry {
            RPCEntry(method: method, isWrite: false, coverage: .cli(path), mcp: mcp)
        }

        public static func read(
            _ method: String, noCLI reason: String, mcp: MCPExposure = .none
        ) -> RPCEntry {
            RPCEntry(method: method, isWrite: false, coverage: .noCLI(reason: reason), mcp: mcp)
        }

        public static func write(
            _ method: String, cli path: String, mcp: MCPExposure = .none
        ) -> RPCEntry {
            RPCEntry(method: method, isWrite: true, coverage: .cli(path), mcp: mcp)
        }

        public static func write(
            _ method: String, noCLI reason: String, mcp: MCPExposure = .none
        ) -> RPCEntry {
            RPCEntry(method: method, isWrite: true, coverage: .noCLI(reason: reason), mcp: mcp)
        }
    }

    /// Methods `RPCWebSocketHandler.localOnlyDenial` refuses outright for a non-local
    /// `/rpc` peer — the unconditional cases only.
    ///
    /// Hoisted here so the export gate can assert `MCP ∩ local-only = ∅` from
    /// `CrowCore`, which runs in the Linux PR lane; `CrowDaemon` (where the real
    /// gate lives) is Darwin-only and its tests do not run on PRs. This is the same
    /// split ADR 0016 already makes for the RPC ledger itself: the authoritative
    /// check lives beside the truth, and a mirror runs where CI can see it.
    ///
    /// `LocalOnlyRPCGateTests` pins this set against `localOnlyDenial` in both
    /// directions, so the mirror cannot drift from the boundary it mirrors.
    /// `set-config` and `defaults-set` are deliberately absent: they are denied
    /// *conditionally*, on payload inspection, and neither is MCP-exported.
    public static let localOnlyRPCMethods: Set<String> = [
        "run-setup",
        "hook-event",
        "open-in-vscode",
        "open-terminal",
        "gateway-get",
        "gateway-set",
        "gateway-machine-key-set",
        "web-password-get",
        "web-password-set",
        "mcp-token-list",
        "mcp-token-mint",
        "mcp-token-revoke",
        "mcp-connect-get",
        "corveil-verify",
        "corveil-reinstall-skill",
        "corveil-connect",
        "corveil-status",
        "corveil-disconnect",
        "corveil-orgs",
        "corveil-list-orgs",
        "corveil-select-org",
        "corveil-deselect-org",
        "corveil-detect-gateways",
        "corveil-link-gateway",
        "machine-set-label",
        "machine-set",
        "machine-fleet-preview",
        "machine-doctor",
        "machine-dispatch-set",
        "dispatch-send",
        "notifications-add-sound",
        "skin-add",
        "page-register",
        "webhook-set",
        "aws-profile-set",
        "aws-profile-remove",
    ]

    /// Why the Claude sign-in writes have no `crow` verb (crow#1616).
    static let claudeAuthNoCLI = """
        The CLI path is Claude Code's own `claude auth login` / `claude auth \
        logout`, which this runs unmodified for the Settings card (a phone has \
        no terminal to run them in).
        """

    /// Why an AWS profile can't be added or removed with a `crow` verb (crow#2014).
    static let awsProfileNoCLI = """
        Adding a profile is the operator's yes to Crow asking AWS about it, and \
        its account number is what a sign-in is checked against. An agent \
        drives the CLI, so a verb would let it give that yes itself. The web \
        UI's Settings → Integrations → AWS is the only way in, and `crow aws \
        status` reads the result.
        """

    /// Why the Inbox's AWS sign-in has no `crow` verb (crow#2014).
    static let awsLoginNoCLI = """
        The CLI path is the AWS CLI's own `aws sso login`, which this runs \
        unmodified for the Inbox (a phone has no terminal to run it in). A verb \
        would print a one-time sign-in link and code into an agent's transcript.
        """

    /// Why a release's version URL can't be allowed with a `crow` verb (crow#2016).
    static let releaseURLNoCLI = """
        Allowing an address is the operator's yes to Crow reading it. An agent \
        writes the recipe the address is in and drives the CLI, so a verb would \
        let it give that yes itself. The web UI's Settings → Integrations → \
        Releases is the only way in, and `crow release urls` reads the result.
        """

    /// Why nothing on a release's card that approves has a `crow` verb or an
    /// MCP tool (crow#2018).
    static let releaseApprovalNoCLI = """
        An approval is the operator's yes to exactly what the release's card \
        shows, and for a tag it makes crowd push. An agent plans the release and \
        drives the CLI and MCP, so a verb or a tool would let it give that yes \
        itself. The card in the web UI is the only way in, `crow release show` \
        reads the result, and `crow release hold` stops a tag from the CLI.
        """

    /// Why the live agent-event stream has no `crow` verb (crow#1620).
    static let agentEventsStreamNoCLI = """
        Binds a push stream to one WebSocket connection: the browser's `/rpc` \
        socket gets a session's events live from its cursor. The Unix socket and \
        `POST /rpc` can't push, so the CLI reads the same events with \
        `crow agent-events`.
        """

    /// Every method reachable through the live router pair — the daemon's
    /// `makeCommandRouter` unioned with the `makeEngineRouter` it falls back to.
    public static let rpcMethods: [RPCEntry] = [
        // Sessions
        .write("new-session", cli: "new-session"),
        .write("rename-session", cli: "rename-session"),
        .write("select-session", cli: "select-session"),
        // When the operator last opened the session; drives SDK sessions'
        // `unseen_completion` (#1621). The web UI calls it on open.
        .write("mark-session-visited", cli: "mark-session-visited"),
        .read("list-sessions", cli: "list-sessions", mcp: .read(scope: .sessionsRead)),
        .read("get-session", cli: "get-session", mcp: .read(scope: .sessionsRead)),
        .read("find-session", cli: "find-session"),
        // MCP `set_session_status` (CROW-1564): `active`, `paused` or `inReview`
        // on a work session only, with the ADR 0019 CROW-1561 guards
        // (`mcp_origin`). `completed` and `archived` stay out.
        .write("set-status", cli: "set-status", mcp: .write(scope: .sessionsStatus)),
        .write("set-locked", cli: "set-locked"),
        // The per-session MCP opt-out (CROW-1562, ADR 0019 CROW-1561 3d). Never
        // `mcp:`: no MCP scope may change it, or a grant could unblock a session
        // for itself. `MCPLedgerExportTests` pins that.
        .write("set-mcp-writes-blocked", cli: "set-mcp-writes-blocked"),
        .write("delete-session", cli: "delete-session"),
        .write("reorder-manager", cli: "reorder-manager"),
        .write("handoff-agent", cli: "handoff-agent"),
        // Start an SDK session's runner with its first prompt (#1622).
        .write("start-agent", cli: "start-agent"),
        // Move a work session's conversation between the terminal and the SDK
        // runtime (crow#1624): stop one, resume the same conversation by id
        // on the other.
        .write("set-runtime", cli: "set-runtime"),
        .read(
            "list-sessions-live",
            noCLI: """
                Web-board streaming read: the same rows as `list-sessions` plus live \
                terminal/agent state, shaped for the browser's poll loop. `crow \
                list-sessions` and `crow get-session` cover the CLI's needs.
                """,
            // MCP-exported despite having no CLI verb: the two axes are independent.
            // `list_stuck_sessions` needs the auto-merge / auto-rebase / PR-check
            // state that rides only here, joined against `list-sessions` (CROW-1004).
            // `get_session` reads one session's row from it too (CROW-1560).
            mcp: .read(scope: .sessionsRead)),
        .write(
            "set-pinned",
            noCLI: """
                Engine method with no caller: `crow set-pinned` in fact sends the \
                `set-locked` RPC (SessionCommands.swift). Either the verb is \
                misrouted or this method is dead — resolve before removing this row.
                """),

        // Session lifecycle
        // MCP `set_session_status` with `move_ticket` (CROW-1564): also moves
        // the ticket on the provider's board, with the same guards as `set-status`.
        .write("mark-in-review", cli: "mark-in-review", mcp: .write(scope: .sessionsStatus)),
        .write("complete-session", cli: "complete-session"),
        .write("set-session-active", cli: "set-session-active"),
        .write("mark-issue-done", cli: "mark-issue-done"),
        .write("add-merge-label", cli: "add-merge-label"),
        // MCP `retry_auto_merge` (CROW-1793): clears the auto-merge watcher's
        // latches on a stuck PR and re-evaluates it, under the same guards as
        // `set_session_status`. No agent runs.
        .write("retry-auto-merge", cli: "retry-auto-merge", mcp: .write(scope: .sessionsStatus)),
        // crow#1817, crow#1977: the one merge gate the watcher, Merge PR and
        // the CI queue share (read-only), the session's merge setting (Ship,
        // Ask me or Hold), and the pushback mechanics (the PR becomes a draft
        // titled `WIP: …`). MCP `set_merge_setting` is the setting alone, under
        // a scope of its own: Ship can end in a merge.
        .read("merge-gate", cli: "merge-gate"),
        .write("set-autonomy", cli: "set-autonomy", mcp: .write(scope: .sessionsMerge)),
        .write("mark-wip", cli: "mark-wip"),
        // crow#1828: hide a session until a time, or until something newer than
        // the snooze needs the operator, and end a snooze early. Not exported
        // over MCP.
        .write("snooze-session", cli: "snooze-session"),
        .write("unsnooze-session", cli: "unsnooze-session"),

        // Metadata & links
        .write("set-ticket", cli: "set-ticket"),
        .write("set-goal", cli: "set-goal"),
        .write("add-link", cli: "add-link"),
        // MCP-exported so `get_session` can report a session's PR link (CROW-1560).
        .read("list-links", cli: "list-links", mcp: .read(scope: .sessionsRead)),
        .write("remove-link", cli: "remove-link"),
        .write("edit-link", cli: "edit-link"),
        .write("transition-ticket", cli: "transition-ticket"),
        .write("resync-jira", cli: "resync-jira"),

        // Worktrees
        .write("add-worktree", cli: "add-worktree"),
        // MCP-exported for `get_session`, which keeps repo and branch and drops
        // the absolute `path` (CROW-1560).
        .read("list-worktrees", cli: "list-worktrees", mcp: .read(scope: .sessionsRead)),

        // Review clones (CROW-1492). The daemon removes PR-supplied harness
        // config from a review session's clone, outside the agent's sandbox.
        .write("review-restrip", cli: "review restrip"),
        // `review body-dir` / `review post` (CROW-1543) are CLI-local, with no
        // RPC and no ledger row: a private directory under the agent user's
        // $TMPDIR and the agent's own `gh pr review`, behind `ReviewBodyPost`.
        // So is `review self-start` (CROW-1766), and `review post --self-review`
        // keeps the post local: both read the opt-in through `workspace-list`
        // and set the `crow/review` status with the agent's own `gh api`.

        // Terminals
        .write("new-terminal", cli: "new-terminal"),
        .read("list-terminals", cli: "list-terminals"),
        .read(
            "get-session-transcript",
            noCLI: """
            Polled by the web Chat view (chat.js) to tail a session's agent \
            transcript as chat events. The transcript file is already on disk for \
            CLI users; a verb would only reformat it.
            """,
            // MCP's get_session_activity reads the tail (CROW-1559). Its own
            // scope, not sessions:read: this is content, not metadata.
            mcp: .read(scope: .transcriptsRead)),
        .read(
            "list-chat-commands",
            noCLI: """
            Feeds the web Chat view's composer `/` menu (skills, slash commands, \
            built-ins). In a terminal, Claude Code's own `/` menu already lists them.
            """),
        // The web Chat view's question card (CROW-1512) and `crow
        // answer-question` (crow#1623): a terminal session's answers are typed
        // into the TUI picker, an SDK session's go to its runtime as data.
        // MCP `answer_question` (CROW-1562), with the ADR 0019 CROW-1561 guards.
        .write("answer-question", cli: "answer-question", mcp: .write(scope: .sessionsPrompt)),
        // crow#1623: answer an SDK session's approval, and stop its turn. MCP
        // `approve_request` refuses accept-for-session, and
        // `interrupt_session` has no force stop: both stay with the operator.
        .write("approve", cli: "approve", mcp: .write(scope: .sessionsPrompt)),
        .write("interrupt", cli: "interrupt", mcp: .write(scope: .sessionsPrompt)),
        // crow#1697: stop one task of an SDK session (a background command,
        // Monitor or subagent), or all of them, while the session goes on.
        // An operator verb: ending another agent's work has no MCP tool.
        .write("stop-agent-task", cli: "stop-agent-task"),
        // crow#1631: the SDK session view's composer. The message queue crowd
        // holds for each SDK session (`crow send --queue` adds to it), and the
        // model, effort and permission mode the session runs with. Operator
        // verbs: changing what an agent runs with, or what it gets next, has
        // no MCP tool.
        .read("queue-list", cli: "queue list"),
        .write("queue-remove", cli: "queue remove"),
        .write("queue-send-now", cli: "queue send-now"),
        .read("get-agent-options", cli: "get-agent-options"),
        .write("set-agent-options", cli: "set-agent-options"),
        .write("warm-agent", noCLI: """
            Starts an SDK session's agent while the operator types in the web \
            composer, so the message doesn't wait for it. `crow send` has its \
            text already and starts the agent itself.
            """),
        .write("close-terminal", cli: "close-terminal"),
        .write("recreate-terminal", cli: "recreate-terminal"),
        .write("relaunch-agent", cli: "relaunch-agent"),
        .write("rename-terminal", cli: "rename-terminal"),
        // MCP `send_prompt` (CROW-1562): the agent terminal only, with the ADR
        // 0019 CROW-1561 guards and delivery rules (`mcp_origin`). An SDK
        // session's agent gets a message through its runtime (crow#1623).
        // `allow_shell` (CROW-1540) is `crow send --allow-shell`: the CLI path
        // refuses a managed terminal whose pane is at a shell without it. The
        // MCP path never reads it and always refuses a shell.
        .write("send", cli: "send", mcp: .write(scope: .sessionsPrompt)),

        // Maintenance
        .write("launch-agent", cli: "launch-agent"),
        .write("retry-readiness", cli: "retry-readiness"),
        .write("restart-manager", cli: "restart-manager"),
        .write("restart-tmux-server", cli: "restart-tmux-server"),
        .write("reload-tmux-config", cli: "reload-tmux-config"),
        .write("open-in-vscode", cli: "open-in-vscode"),
        .write("open-terminal", cli: "open-terminal"),

        // Board & workflow
        .read("list-tickets", cli: "list-tickets", mcp: .read(scope: .boardRead)),
        .read("list-reviews", cli: "list-reviews", mcp: .read(scope: .boardRead)),
        .write("refresh-tickets", cli: "refresh-tickets"),
        // MCP `start_work`, `start_review` and `create_manager` (CROW-1563):
        // `sessions:spawn`, with the ADR 0019 CROW-1561 guards (`mcp_origin`).
        // The batch variants stay unexported. `start-review` takes a `runtime`
        // (crow#1635): `crow start-review --runtime`, MCP `runtime`.
        .write("work-on-issue", cli: "work-on-issue", mcp: .write(scope: .sessionsSpawn)),
        .write("batch-work-on-issues", cli: "batch-work-on-issues"),
        .write("start-review", cli: "start-review", mcp: .write(scope: .sessionsSpawn)),
        // Deterministic `/crow-workspace <url>` in crowd (crow#1803). MCP's
        // `start_work` reaches it through `work-on-issue`.
        .write("start-work", cli: "start-work"),
        // What New shows before Start (crow#1988): what a link is, and the
        // agents, models, efforts and modes it offers.
        .read("start-preview", cli: "start-preview"),
        .read("start-options", cli: "start-options"),
        // A ticketless child session that owns its next PR (crow#1823). MCP
        // `spawn_child` under `sessions:spawn`, with the ADR 0019 CROW-1561
        // guards (`mcp_origin`).
        .write("spawn-child", cli: "spawn-child", mcp: .write(scope: .sessionsSpawn)),
        // Second PRs a session opened that no session watches (crow#1833): the
        // open offers, and "not separate work". Accepting one is `spawn-child
        // --pr`.
        .read("pr-offer-list", cli: "pr-offer list"),
        .write("pr-offer-dismiss", cli: "pr-offer dismiss"),
        // Puts away an Inbox card that is no session and has nothing to answer.
        .write("inbox-dismiss", cli: "inbox dismiss"),
        // Every start from a ticket link, which the Dispatch log page reads
        // (crow#1805).
        .read("list-dispatch-log", cli: "dispatch-log"),
        // `create-manager --runtime terminal|sdk` (crow#1634) is a param of
        // the same verb.
        .write("create-manager", cli: "create-manager", mcp: .write(scope: .sessionsSpawn)),
        .write("quick-action", cli: "quick-action"),
        .read(
            "get-pr-status",
            noCLI: """
                Per-row PR badge fetch for the web Reviews board, called once per \
                visible card. `crow list-reviews` already returns the same PR state \
                for every review in one payload, which is the shape a script wants.
                """),
        .read(
            "list-agents",
            noCLI: """
                Populates the agent picker in the web session-create sheet. `crow \
                agents list` covers the CLI's need to enumerate agents via \
                `agents-get`, whose `known` array is a superset of this payload \
                (CROW-811) — this method is the older, picker-shaped read.
                """),
        .write(
            "batch-start-review",
            noCLI: """
                Backs the Reviews board's multi-select "Start Review (N)" button \
                (#869). The CLI equivalent is looping `crow start-review --url`, \
                which reports per-URL failures instead of one batch result.
                """),

        // Analytics
        .read("get-scorecard", cli: "get-scorecard"),
        .read("get-merge-numbers", cli: "get-merge-numbers"),
        .write("rebuild-scorecard", cli: "rebuild-scorecard"),
        .read("get-state", cli: "get-state"),
        .read("list-artifacts", cli: "list-artifacts"),

        // TUI form-factor recording (CROW-1255). `export` is CLI-only local
        // copy from `get.dir` — no RPC, no ledger row (1 MB Unix-socket cap).
        .write("tui-record-start", cli: "tui record start"),
        .write("tui-record-stop", cli: "tui record stop"),
        .write("tui-record-mark", cli: "tui record mark"),
        .read("tui-record-list", cli: "tui record list"),
        .read("tui-record-get", cli: "tui record get"),
        .read("tui-record-log", cli: "tui record log"),
        .write("tui-record-delete", cli: "tui record delete"),
        .write("tui-record-hud", cli: "tui record hud"),
        .read(
            "get-session-terminal-preview",
            noCLI: """
                Web session-switcher preview: best-effort tmux pane tail for the \
                highlighted card (CROW-976). No CLI verb — the switcher is \
                browser-only and fetches on demand.
                """),

        // Settings
        // `defaults-get` is deliberately un-gated on `/rpc`; `defaults-set` is
        // local-only when the request carries `binaries` (CROW-810).
        .read("defaults-get", cli: "defaults get"),
        .write("defaults-set", cli: "defaults set"),
        .read("agents-get", cli: "agents list"),
        .write("agents-set", cli: "agents set"),
        .read("agent-runtime-status", cli: "agents runtime-status"),
        // An SDK session's events (crow#1620). The live stream binds to one
        // `/rpc` WebSocket connection, so its two methods have no verb; the
        // CLI reads the same events by cursor.
        .read("get-agent-events", cli: "agent-events"),
        .read(
            "get-agent-snapshot",
            noCLI: """
            Pages the browser's SDK session view back through older items, one \
            thread at a time (`thread_id`: `main`, the default, or a subagent's \
            task call), from the main thread's snapshot `agent-events-subscribe` \
            answers with, about `max_bytes` of items a page; a subagent's thread \
            opens on its newest page from here \
            (crow#1732). The CLI reads the same session by cursor with \
            `crow agent-events`.
            """),
        .read("agent-events-subscribe", noCLI: agentEventsStreamNoCLI),
        .read("agent-events-unsubscribe", noCLI: agentEventsStreamNoCLI),
        // Claude sign-in for Agent SDK sessions (crow#1616). Status has a verb;
        // the four writes run Claude Code's own `claude auth` unmodified, which
        // is also the CLI path.
        .read("claude-auth-status", cli: "agents auth-status"),
        .write("claude-auth-login-start", noCLI: claudeAuthNoCLI),
        .write("claude-auth-login-code", noCLI: claudeAuthNoCLI),
        .write("claude-auth-login-cancel", noCLI: claudeAuthNoCLI),
        .write("claude-auth-logout", noCLI: claudeAuthNoCLI),
        // Noticing an AWS sign-in (crow#2014): what a session waits on, and
        // whether a profile is signed in. Not exported over MCP.
        .read("get-aws-sign-in", cli: "aws status"),
        .write("aws-check", cli: "aws check"),
        .write("aws-wait", cli: "aws wait"),
        .write("aws-wait-cancel", cli: "aws cancel-wait"),
        .write("aws-profile-set", noCLI: awsProfileNoCLI),
        .write("aws-profile-remove", noCLI: awsProfileNoCLI),
        .write("aws-login-start", noCLI: awsLoginNoCLI),
        .write("aws-login-cancel", noCLI: awsLoginNoCLI),
        // CROW-812. Ledgered here rather than in #884 because that PR and the
        // gate itself (#883) landed concurrently, so neither saw the other —
        // `main` fails this check without these two rows.
        .read("automation-get", cli: "automation get"),
        .write("automation-set", cli: "automation set"),
        // crow#1787: the experimental CI queue controller. Un-gated on `/rpc`
        // (no secrets, and its buttons must work from a phone).
        // `ci-queue-control` backs every action verb (hold, release, order,
        // stop, start, let-run, ack, relabel, leave); `hold` is the row's
        // representative path.
        .read("get-ci-queue", cli: "ci-queue status"),
        .write("ci-queue-set", cli: "ci-queue set"),
        .write("ci-queue-control", cli: "ci-queue hold"),
        // crow#1978, crow#1983: the merge train, and where it acts. Un-gated on
        // `/rpc` like the CI queue: no secrets, and the page's buttons must work
        // from a phone.
        .read("get-merge-train", cli: "merge-train status"),
        .read("get-merge-train-comparison", cli: "merge-train compare"),
        .write("merge-train-set", cli: "merge-train set"),
        // crow#1810: trial flags. Un-gated on `/rpc`, like the CI queue: no
        // secrets, and Settings → Experimental → Trials toggles them from any
        // browser. Not exported over MCP. `flag-set` backs `flag on`, `flag
        // off` and `flag clear`; `on` is the row's representative path.
        .read("flag-list", cli: "flag list"),
        .write("flag-set", cli: "flag on"),
        .write("flag-verdict", cli: "flag verdict"),
        // crow#1801: the web client's diagnostic log. Un-gated on `/rpc`: the
        // client that needs it is an iPad, and the events carry counts, ids
        // and timings only.
        .write(
            "web-diag",
            noCLI: """
                The web client's own batch append (web-diag.js): counts, ids and \
                timings from the page that sends it, which only that page can \
                measure. Agents read the log with `crow web-diag tail`.
                """),
        .read("list-web-diag", cli: "web-diag tail"),
        // CROW-809. Un-gated on `/rpc`: the payloads carry no credential, since
        // the per-workspace gateway is excluded from them rather than gated.
        .read("workspace-list", cli: "workspace list"),
        .read("workspace-get", cli: "workspace get"),
        // crow#1834: the repos cloned in one workspace, for the web
        // New's repo picker.
        .read("workspace-repos", cli: "workspace repos"),
        .write("workspace-add", cli: "workspace add"),
        .write("workspace-edit", cli: "workspace edit"),
        .write("workspace-remove", cli: "workspace remove"),
        .read("telemetry-get", cli: "telemetry get"),
        .write("telemetry-set", cli: "telemetry set"),
        .read("cleanup-get", cli: "cleanup get"),
        .write("cleanup-set", cli: "cleanup set"),
        .read("logsync-get", cli: "logsync get"),
        .write("logsync-set", cli: "logsync set"),
        // Historical session backfill (CROW-1075). `scan` reconciles on-disk
        // transcripts; `upload` pushes a user-selected set through the live path.
        .read("backfill-scan", cli: "backfill scan"),
        .write("backfill-upload", cli: "backfill upload"),
        .read("ui-get", cli: "ui get"),
        .write("ui-set", cli: "ui set"),
        .read("terminal-get", cli: "terminal get"),
        .write("terminal-set", cli: "terminal set"),
        .read("version-update-get", cli: "version get"),
        .write("version-update-set", cli: "version set"),
        .write("version-update-check", cli: "version check"),
        .read("notifications-get", cli: "notifications get"),
        .write("notifications-set", cli: "notifications set"),
        .write("notifications-add-sound", cli: "notifications add-sound"),
        .write("notifications-remove-sound", cli: "notifications remove-sound"),
        // Push to devices with Crow closed (ADR 0053).
        .read("push-device-list", cli: "notifications devices"),
        .write("push-device-add", noCLI: """
            A subscription is made by the browser it is for, after its own \
            permission prompt: there is nothing to pass from a shell. \
            `notifications devices`, `set-device`, `remove-device` and \
            `test-push` cover the rest.
            """),
        .write("push-device-set", cli: "notifications set-device"),
        .write("push-device-remove", cli: "notifications remove-device"),
        .write("push-test", cli: "notifications test-push"),
        // A finished session's reply, posted to a webhook (ADR 0054). None is
        // on MCP: a webhook is the operator's, and agents aren't told of it.
        .read("webhook-list", cli: "webhook list"),
        .write("webhook-set", cli: "webhook set"),
        .write("webhook-remove", cli: "webhook remove"),
        .write("webhook-route", cli: "webhook route"),
        .write("webhook-test", cli: "webhook test"),
        // Web UI skins (CROW-1334). `export` is `skin-get` written to a file by
        // the CLI, so it has no RPC of its own.
        .read("skin-list", cli: "skin list"),
        .read("skin-get", cli: "skin get"),
        .write("skin-create", cli: "skin create"),
        .write("skin-add", cli: "skin add"),
        .write("skin-remove", cli: "skin remove"),
        .write("skin-default-set", cli: "skin default set"),
        .write("skin-default-clear", cli: "skin default clear"),
        // Decision-page registry (CROW-1712): `{devRoot}/.claude/pages.json`.
        // The skills register on every publish; the control room, the
        // Artifacts strip and MCP read `page-list`. MCP's `list_pages` and
        // `get_page` (CROW-1716) read `page-list` and `page-get` under
        // sessions:read: which pages exist, what each asks, and what waits.
        .write("page-register", cli: "page register"),
        .read("page-list", cli: "page list", mcp: .read(scope: .sessionsRead)),
        .read("page-get", cli: "page get", mcp: .read(scope: .sessionsRead)),
        .write("page-remove", cli: "page remove"),
        // Release records and recipes (crow#2015, ADR 0046), kept in
        // Application Support. Those with a verb record and read: none tags,
        // approves or deploys. What the operator approves on the card has no
        // verb at all, with the reason on its rows (crow#2018). Not exported
        // over MCP.
        .write("release-plan", cli: "release plan"),
        .read("release-changes", cli: "release changes"),
        .write("release-hold", cli: "release hold"),
        .write("release-ask", cli: "release ask"),
        .write("release-clear", cli: "release clear"),
        .write("release-order", cli: "release order"),
        .read("release-list", cli: "release list"),
        .read("release-get", cli: "release show"),
        .write("release-recipe-set", cli: "release recipe set"),
        .read("release-recipe-get", cli: "release recipe show"),
        // Following a planned release (crow#2016). It only reads GitHub.
        .write("release-watch", cli: "release watch"),
        .write("release-read-add", cli: "release add-read"),
        // What the release's card shows (crow#2017).
        .write("release-note", cli: "release note"),
        .read("release-urls", cli: "release urls"),
        .write("release-version-url-allow", noCLI: releaseURLNoCLI),
        .write("release-approve", noCLI: releaseApprovalNoCLI),
        .write("release-tag-cancel", noCLI: releaseApprovalNoCLI),
        .write("release-stop", noCLI: releaseApprovalNoCLI),
        // Going on after a failure, and closing without tests (crow#2019). The
        // session only writes down a roll-back, and how it went.
        .write("release-choose", noCLI: releaseApprovalNoCLI),
        .write("release-close", noCLI: releaseApprovalNoCLI),
        // How a check that waited for its date went, when a person says so (crow#2021).
        .write("release-later-answer", noCLI: releaseApprovalNoCLI),
        .write("release-rollback", cli: "release rollback"),
        .read(
            "get-config",
            noCLI: """
                Ships the whole AppConfig as one opaque JSON blob to the web Settings \
                modal. The CLI reads config per area instead (`telemetry get`, \
                `cleanup get`, `ui get`, `notifications get`, `gateway get`), which is \
                what `configFields` below tracks field by field.
                """),
        .write(
            "set-config",
            noCLI: """
                Whole-config write behind the web Settings modal — it replaces every \
                field at once, so exposing it as a verb would hand scripts a \
                read-modify-write race against the daemon. The CLI writes per area; \
                `configFields` below is the ledger of which fields still lack a verb.
                """),
        .write(
            "run-setup",
            noCLI: """
                Runs the workspace `setup.sh` on the daemon host with the caller's \
                environment; local-only on `/rpc` for that reason \
                (RPCWebSocketHandler.localOnlyDenial). `crow setup` is the CLI path \
                and runs the wizard in-process rather than over the socket.
                """),

        // Secrets — local-socket only (CROW-815); see RPCWebSocketHandler.localOnlyDenial.
        .read("gateway-get", cli: "gateway get"),
        // `gateway clear` and `web-password clear` reuse the same write RPC with a
        // clearing payload, so only the `set` verb is named here.
        .write("gateway-set", cli: "gateway set"),
        // ADR 0057. `gateway machine-key clear` and `confirm-org` reuse it too.
        .write("gateway-machine-key-set", cli: "gateway machine-key set"),
        .read("web-password-get", cli: "web-password status"),
        .write("web-password-set", cli: "web-password set"),

        // MCP bearer tokens — local-socket only (CROW-1004), for the same reason as
        // the two blocks above: `mcp-token-mint` returns the plaintext token exactly
        // once, and a remote peer that could mint one would be issuing itself the
        // credential that gates remote access. `mcp-token-list` is gated alongside
        // them even though it returns no secret, matching `web-password-get`.
        //
        // These methods are NOT MCP-exported. They are writes plus a secret read,
        // and the MCP surface is read-only — `MCPLedgerExportTests` enforces both.
        .read("mcp-token-list", cli: "mcp token list"),
        .write("mcp-token-mint", cli: "mcp token mint"),
        .write("mcp-token-revoke", cli: "mcp token revoke"),

        // Where an MCP client should connect (CROW-1705). `mcp-connect-get` is
        // local-only, gated beside the token verbs it reports on: it returns the
        // bound host and port, the last origin seen through a trusted proxy and
        // the count of live tokens. `mcp-public-url-set` writes a non-secret
        // field that `set-config` already carries remotely, so it is not gated;
        // `mcp public-url clear` reuses it with `clear: true`, like `gateway clear`.
        // Neither is MCP-exported.
        .read("mcp-connect-get", cli: "mcp connect"),
        .write("mcp-public-url-set", cli: "mcp public-url set"),

        // Corveil CLI (CROW-1011). Local-only, because both execute
        // `defaults.binaries["corveil"]` on the daemon host.
        //
        // Both are `.write` despite neither touching config: `isWrite` means
        // "performs an action", and spawning a process on the host is the most
        // action a row here describes. Reading them as `.read` would make them
        // candidates for MCP export, which is exactly wrong.
        .write("corveil-verify", cli: "corveil verify"),
        .write("corveil-reinstall-skill", cli: "corveil reinstall-skill"),

        // Corveil connection — the local-only write path (CROW-1120). The "door"
        // the OAuth client (corveil/crow#1119) and org provisioning
        // (corveil/crow#1121) persist a `CorveilConnection` through, never
        // `set-config`, because it holds OAuth tokens. All are local-only on
        // `/rpc` (RPCWebSocketHandler.localOnlyDenial): the writes author a
        // credential, and the reads are gated alongside them so the connection
        // is one local-only surface — the `mcp-token-list` precedent.
        //
        // `corveil-status`/`corveil-orgs`/`corveil-list-orgs` return only
        // non-secret fields — never a token or key value — so they are safe reads;
        // they are gated for surface-coherence, not because they leak. NOT
        // MCP-exported: the surface is a credential store and the MCP server is
        // read-only.
        //
        // `corveil-list-orgs` reads the user's Corveil memberships (cached) with
        // the OAuth bearer; `corveil-select-org`/`corveil-deselect-org` mint/reuse
        // and revoke the one per-org gateway key (corveil/crow#1121).
        .write("corveil-connect", cli: "corveil connect"),
        .read("corveil-status", cli: "corveil status"),
        .write("corveil-disconnect", cli: "corveil disconnect"),
        .read("corveil-orgs", cli: "corveil orgs"),
        .read("corveil-list-orgs", cli: "corveil list-orgs"),
        .write("corveil-select-org", cli: "corveil select-org"),
        .write("corveil-deselect-org", cli: "corveil deselect-org"),

        // Corveil gateway migration (CROW-1126) — detect manual x-citadel-api-key
        // gateways and adopt an existing key into the connection as an org's key.
        // Both local-only alongside the connection verbs (the read reports redacted
        // key prefixes; the write authors a credential into the connection).
        .read("corveil-detect-gateways", cli: "corveil detect-gateways"),
        .write("corveil-link-gateway", cli: "corveil link-gateway"),

        // crow#1821: this machine's identity. `machine-get` is un-gated on
        // `/rpc` (no secret: destinations are named by base URL and
        // workspaces), so Settings → Integrations shows it in any browser.
        // `machine-set-label` is local-only, like the Corveil connection
        // verbs. Neither is exported over MCP.
        .read("machine-get", cli: "machine show"),
        // crow#1825: the next live-state push, built and not sent. A read,
        // local-only (it may run `op read` to group workspaces by key).
        .read("machine-fleet-preview", cli: "machine fleet-preview"),
        // Why this machine can't take work. Local-only: it reads the gateway
        // keys (`op read`) and names folders on this machine.
        .read("machine-doctor", cli: "machine doctor"),
        .write("machine-set-label", cli: "machine label"),

        // crow#1824: sending a session to another of your machines. The
        // opt-in (`machine-dispatch-set`) and the send (`dispatch-send`) are
        // local-only: one opens this machine to sessions sent from elsewhere,
        // the other spends the Corveil key. Approve and decline answer the
        // Inbox's Dispatch card, so a signed-in browser may call them. None is
        // exported over MCP.
        .read("machine-dispatch-get", cli: "machine dispatch show"),
        .write("machine-dispatch-set", cli: "machine dispatch enable"),
        .write("machine-dispatch-approve", cli: "machine dispatch approve"),
        .write("machine-dispatch-decline", cli: "machine dispatch decline"),
        .read("machines-list", cli: "machines list"),
        .write("dispatch-send", cli: "dispatch"),
        .read("dispatch-get", cli: "dispatch-status"),

        // crow#1832: picking the machine a session runs on. `machine-set`
        // (whether this machine stays up) is local-only, like the label. The
        // weights are this crowd's own preferences and carry no secret, so
        // Settings sets them from any signed-in browser; the pick log is a
        // read. `create-manager --host` is a param of `create-manager`, gated
        // local-only on /rpc when it names another machine or `auto`, and so is
        // `spawn-child --host` (crow#1941) of `spawn-child`. None is exported
        // over MCP, and both params are refused over it.
        .write("machine-set", cli: "machine set"),
        .write("machines-weight-set", cli: "machines weight"),
        .read("machines-picks-get", cli: "machines picks"),
        // ADR 0055: the operator's other Crows, found on Tailscale. A read with
        // no secret in it, open to a signed-in browser.
        .read("machines-peers-get", cli: "machines peers"),

        // Jobs
        .read("job-list", cli: "job list"),
        .read("job-get", cli: "job get"),
        .write("job-add", cli: "job add"),
        .write("job-edit", cli: "job edit"),
        .write("job-enable", cli: "job enable"),
        .write("job-disable", cli: "job disable"),
        .write("job-delete", cli: "job delete"),
        .write("job-duplicate", cli: "job duplicate"),
        .write("job-run", cli: "job run"),
        // Shared jobs (CROW-1607, ADR 0036).
        .write("job-share", cli: "job share"),
        .write("job-unshare", cli: "job unshare"),
        .read("job-shared-repo-get", cli: "job shared-repo get"),
        // `job shared-repo clear` reuses `job-shared-repo-set` with `clear: true`,
        // like `gateway clear`, so only `set` is named here.
        .write("job-shared-repo-set", cli: "job shared-repo set"),
        .write(
            "run-job",
            noCLI: """
                Internal scheduler entry point: fires a job on the daemon's own \
                timer path, bypassing the enabled/schedule checks a user-initiated \
                run must honour. `crow job run` is the user-facing verb.
                """),

        // Scratch / pre-ticket ideas (CROW-1231). Reads are MCP-exported at
        // `todos:read`. `todo-add` is exported at `todos:write` (CROW-1491, ADR
        // 0019 amendment). `todo-explore` / `todo-ticket` launch a Manager, so
        // they are `sessions:spawn` writes (#1496, ADR 0019 CROW-1561 decision
        // 4(b)) with that scope's guards. `todo-work` and `todo-talk` stay
        // CLI/web-only: their MCP equivalents are `start_work` and
        // `send_prompt`, as is every other todo write. `TodoItem` lives in
        // `store.json`, not `AppConfig`, so its fields have no `configFields` row:
        // the item's `workspace` (CROW-1383) and `agent_kind` (CROW-1387) are
        // covered by `todo add --workspace/--agent` / `todo edit
        // --workspace/--agent` here and read back by `todo list` / `todo get`.
        // The web Explore/Ticket dialog's one-launch `workspace` / `agent_kind`
        // overrides are `todo explore|ticket --workspace/--agent`.
        .read("todo-list", cli: "todo list", mcp: .read(scope: .todosRead)),
        .read("todo-get", cli: "todo get", mcp: .read(scope: .todosRead)),
        .write("todo-add", cli: "todo add", mcp: .write(scope: .todosWrite)),
        .write("todo-edit", cli: "todo edit"),
        .write("todo-delete", cli: "todo delete"),
        .write("todo-done", cli: "todo done"),
        .write("todo-reopen", cli: "todo reopen"),
        .write("todo-park", cli: "todo park"),
        .write("todo-drop", cli: "todo drop"),
        .write("todo-link", cli: "todo link"),
        .write("todo-explore", cli: "todo explore", mcp: .write(scope: .sessionsSpawn)),
        .write("todo-ticket", cli: "todo ticket", mcp: .write(scope: .sessionsSpawn)),
        .write("todo-work", cli: "todo work"),
        .write("todo-talk", cli: "todo talk"),

        // Agent hooks — emitted by agent hook processes over the 0600 Unix
        // socket only; local-only on `/rpc` (RPCWebSocketHandler.localOnlyDenial,
        // #903) so a remote peer can't forge session state or poison the
        // unresolved-drop log's dedup cap.
        .write("hook-event", cli: "hook-event"),
    ]

    // MARK: - Config fields

    /// One leaf field of ``AppConfig``, addressed by dotted path. Collection and
    /// dictionary elements are addressed with a `[]` segment — e.g.
    /// `workspaces[].jiraJQL`, `notifications.eventSettings[].soundName`.
    public struct ConfigEntry: Sendable, Equatable {
        public let path: String
        /// How a user reads this field back without opening the web UI.
        public let read: Coverage
        /// How a user changes it.
        public let write: Coverage

        public static func field(_ path: String, read: String, write: String) -> ConfigEntry {
            ConfigEntry(path: path, read: .cli(read), write: .cli(write))
        }

        /// Neither readable nor writable from the CLI — one reason covers both.
        public static func field(_ path: String, noCLI reason: String) -> ConfigEntry {
            ConfigEntry(path: path, read: .noCLI(reason: reason), write: .noCLI(reason: reason))
        }

        public static func field(_ path: String, read: String, writeNoCLI: String) -> ConfigEntry {
            ConfigEntry(path: path, read: .cli(read), write: .noCLI(reason: writeNoCLI))
        }

        public static func field(_ path: String, readNoCLI: String, write: String) -> ConfigEntry {
            ConfigEntry(path: path, read: .noCLI(reason: readNoCLI), write: .cli(write))
        }
    }

    /// Every leaf field of ``AppConfig``, as produced by the `Mirror` walk in
    /// `ParityGateTests`. The two sets must match exactly, so a new config field
    /// fails the build until someone decides whether it gets a verb.
    ///
    /// The rows below are the honest state of the milestone. The settings blocks
    /// that already have verbs are covered: `telemetry`, `cleanup`, `sidebar`,
    /// `notifications`, gateways and jobs, `defaults` since CROW-810, agent
    /// selection since CROW-811, `workspaces[].*` since CROW-809, the automation
    /// toggles since CROW-812, `terminal.*` since CROW-1085 and
    /// `corveilConnection.*` since CROW-1120 (`crow corveil`). What the web
    /// Settings tab still owns exclusively is `jiraCredential.*`; the `webAuth`
    /// hash and salt are writable but readable nowhere.
    ///
    /// Coverage is per-direction, so a covered block can still hold a read-only
    /// row — the server-assigned `jobs[].id`/`createdAt`/`lastRunAt`/`runs`,
    /// `workspaces[].id`/`cli`, `defaults.excludeDirs` and
    /// `defaults.mirrorClaudeMCPToCodex` all carry a write exemption. Read the
    /// row, not the `MARK` above it.
    /// Why a job's run history (CROW-1606) has no write verb.
    static let jobRunHistoryWhy = """
        Run history, written by the scheduler as each run lands (sent, waited, \
        skipped or failed). Runtime bookkeeping like `lastRunAt`, not a setting.
        """

    public static let configFields: [ConfigEntry] = [
        // MARK: Covered — settings blocks with dedicated verbs

        .field("telemetry.enabled", read: "telemetry get", write: "telemetry set"),
        .field("telemetry.port", read: "telemetry get", write: "telemetry set"),
        .field("telemetry.retentionDays", read: "telemetry get", write: "telemetry set"),

        .field("cleanup.enabled", read: "cleanup get", write: "cleanup set"),
        .field("cleanup.retentionHours", read: "cleanup get", write: "cleanup set"),

        .field("versionUpdate.enabled", read: "version get", write: "version set"),
        .field("versionUpdate.intervalHours", read: "version get", write: "version set"),

        .field("sidebar.hideSessionDetails", read: "ui get", write: "ui set"),
        .field("sidebar.moveIdleToLater", read: "ui get", write: "ui set"),
        .field("sidebar.brandmarkColor", read: "ui get", write: "ui set"),

        .field("webDefaultSkin", read: "skin list", write: "skin default set"),

        .field("publicURL", read: "mcp connect", write: "mcp public-url set"),

        .field("switcher.enabled", read: "ui get", write: "ui set"),
        .field("switcher.binding", read: "ui get", write: "ui set"),
        .field("switcher.captureInTerminal", read: "ui get", write: "ui set"),
        .field("switcher.order", read: "ui get", write: "ui set"),
        .field("switcher.preview", read: "ui get", write: "ui set"),
        .field("switcher.include.managers", read: "ui get", write: "ui set"),
        .field("switcher.include.jobs", read: "ui get", write: "ui set"),
        .field("switcher.include.reviews", read: "ui get", write: "ui set"),
        .field("switcher.include.active", read: "ui get", write: "ui set"),
        .field("switcher.include.paused", read: "ui get", write: "ui set"),
        .field("switcher.include.inReview", read: "ui get", write: "ui set"),
        .field("switcher.include.completed", read: "ui get", write: "ui set"),
        .field("switcher.include.archived", read: "ui get", write: "ui set"),
        .field("chatView.enabled", read: "ui get", write: "ui set"),
        .field("debugMode.enabled", read: "ui get", write: "ui set"),

        .field("notifications.globalMute", read: "notifications get", write: "notifications set"),
        .field("notifications.soundEnabled", read: "notifications get", write: "notifications set"),
        .field(
            "notifications.systemNotificationsEnabled",
            read: "notifications get", write: "notifications set"),
        .field(
            "notifications.eventSettings[].enabled",
            read: "notifications get", write: "notifications set"),
        .field(
            "notifications.eventSettings[].soundEnabled",
            read: "notifications get", write: "notifications set"),
        .field(
            "notifications.eventSettings[].systemNotificationEnabled",
            read: "notifications get", write: "notifications set"),
        .field(
            "notifications.eventSettings[].soundName",
            read: "notifications get", write: "notifications set"),
        .field("notifications.voiceEnabled", read: "notifications get", write: "notifications set"),
        .field("notifications.voiceName", read: "notifications get", write: "notifications set"),
        .field("notifications.voiceRate", read: "notifications get", write: "notifications set"),
        .field("notifications.voiceVolume", read: "notifications get", write: "notifications set"),
        .field("notifications.chimeBeforeVoice", read: "notifications get", write: "notifications set"),
        .field(
            "notifications.eventSettings[].voiceEnabled",
            read: "notifications get", write: "notifications set"),
        .field(
            "notifications.eventSettings[].voiceTemplate",
            read: "notifications get", write: "notifications set"),

        // Gateways and the web password are local-socket only (CROW-815).
        .field("managerGateway.baseURL", read: "gateway get", write: "gateway set"),
        .field("managerGateway.customHeaders", read: "gateway get", write: "gateway set"),
        .field("managerGateway.codexUpstream", read: "gateway get", write: "gateway set"),
        .field("managerGateway.machineKey", noCLI: """
            Always unset: dispatch runs for workspaces, never for the Manager \
            gateway, so nothing reads a machine key here. The field exists only \
            because both gateways share one type (ADR 0057).
            """),
        .field("managerGateway.machineKeyOrg", noCLI: """
            Always unset, like the Manager gateway's machineKey: it confirms the \
            org a machine key is checked against (ADR 0057).
            """),
        .field("workspaces[].gateway.baseURL", read: "gateway get", write: "gateway set"),
        .field("workspaces[].gateway.customHeaders", read: "gateway get", write: "gateway set"),
        .field("workspaces[].gateway.codexUpstream", read: "gateway get", write: "gateway set"),
        // ADR 0057. The read names its kind, never the key.
        .field("workspaces[].gateway.machineKey", read: "gateway get", write: "gateway machine-key set"),
        .field("workspaces[].gateway.machineKeyOrg", read: "gateway get", write: "gateway machine-key confirm-org"),

        // Session-log collector behavior knobs (CROW-1056; slimmed in CROW-1070).
        // No longer local-only: the block holds no credential and no opt-in (both
        // are per-workspace via the gateway), so it round-trips over `set-config`
        // (Settings → General → Session logs) and the `crow logsync` CLI alike.
        .field("logSync.retentionDays", read: "logsync get", write: "logsync set"),
        .field("logSync.quietPeriodMinutes", read: "logsync get", write: "logsync set"),
        .field("logSync.maxUploadBytes", read: "logsync get", write: "logsync set"),

        .field("webAuth.iterations", read: "web-password status", write: "web-password set"),
        .field(
            "webAuth.hashB64",
            readNoCLI: """
                The PBKDF2 hash is never read back by anything — not the CLI, not the \
                web UI. `crow web-password status` reports only that a password is \
                set. Exposing it would defeat storing a hash rather than the password.
                """,
            write: "web-password set"),
        .field(
            "webAuth.saltB64",
            readNoCLI: """
                Salt for the password hash above; never read back by any surface, for \
                the same reason. Written as a unit with the hash by `web-password set`.
                """,
            write: "web-password set"),

        // MARK: Covered — MCP bearer tokens (CROW-1004)

        // Local-socket only, like the two blocks above. Every field is minted
        // server-side by `mcp token mint`; the only other write is deletion via
        // `mcp token revoke`, so each row's write verb is the mint.
        .field("mcpTokens[].name", read: "mcp token list", write: "mcp token mint"),
        .field("mcpTokens[].scopes", read: "mcp token list", write: "mcp token mint"),
        .field("mcpTokens[].expiresAt", read: "mcp token list", write: "mcp token mint"),
        .field(
            "mcpTokens[].id",
            read: "mcp token list",
            writeNoCLI: """
                Server-assigned UUID, minted by `mcp token mint` and thereafter the \
                handle `mcp token revoke --id` takes. Not user-settable by design.
                """),
        .field(
            "mcpTokens[].prefix",
            read: "mcp token list",
            writeNoCLI: """
                The first 8 characters of the minted token, stored so a human can \
                tell two tokens apart in a listing. Derived from the secret at mint \
                time; setting it independently would make the listing lie.
                """),
        .field(
            "mcpTokens[].createdAt",
            read: "mcp token list",
            writeNoCLI: """
                Server-assigned mint timestamp. Not user-settable — a token that \
                could claim to be older than it is would defeat any audit of when \
                access was granted.
                """),
        .field(
            "mcpTokens[].hashB64",
            readNoCLI: """
                The SHA-256 of the token is never read back by anything — not the \
                CLI, not the web UI. `mcp token list` reports the name, prefix, \
                scopes and expiry only. Exposing it would defeat storing a hash \
                rather than the token.
                """,
            write: "mcp token mint"),
        .field(
            "mcpTokens[].grantID",
            read: "mcp token list",
            writeNoCLI: """
                Set only when the OAuth token endpoint issues an access token under a \
                grant (CROW-1465). A minted token has none; a user-settable link would \
                let one token borrow another grant's revocation.
                """),

        // MARK: Covered — MCP OAuth grants (CROW-1465)

        // Created only by the `/oauth/authorize` consent page, which requires the
        // web password, and removed only by `mcp token revoke`. Listed (redacted)
        // by `mcp token list`. No CLI writes a grant, because a grant is the
        // operator approving a specific client in a browser; a CLI that minted one
        // would skip the step that shows which client is being approved.
        .field(
            "mcpOAuthGrants[].id",
            read: "mcp token list",
            writeNoCLI: """
                Server-assigned UUID, created when the operator approves a client on \
                the consent page; thereafter the handle `mcp token revoke --id` takes.
                """),
        .field(
            "mcpOAuthGrants[].clientID",
            read: "mcp token list",
            writeNoCLI: """
                Issued by dynamic client registration at `/oauth/register` and bound to \
                the grant at consent. Changing it would hand the grant to another client.
                """),
        .field(
            "mcpOAuthGrants[].clientName",
            read: "mcp token list",
            writeNoCLI: """
                The name the client registered with, shown on the consent page and in \
                listings. Self-asserted by the client at registration, not a setting.
                """),
        .field(
            "mcpOAuthGrants[].redirectURIs",
            read: "mcp token list",
            writeNoCLI: """
                Registered by the client and approved by the operator on the consent \
                page. Editing it would redirect authorization codes somewhere unapproved.
                """),
        .field(
            "mcpOAuthGrants[].scopes",
            read: "mcp token list",
            writeNoCLI: """
                The scopes ticked on the consent page. Widening them outside consent \
                would grant access the operator never approved; revoke and reconnect.
                """),
        .field(
            "mcpOAuthGrants[].resource",
            read: "mcp token list",
            writeNoCLI: """
                The public /mcp URL the client named in its RFC 8707 resource \
                parameter at authorization. Protocol state, not a setting.
                """),
        .field(
            "mcpOAuthGrants[].createdAt",
            read: "mcp token list",
            writeNoCLI: """
                Server-assigned consent timestamp. Not user-settable, for the same \
                audit reason as `mcpTokens[].createdAt`.
                """),
        .field(
            "mcpOAuthGrants[].refreshTokenHashB64",
            noCLI: """
                SHA-256 of the current refresh token, written by the token endpoint and \
                never read back by any surface. Exposing or setting it would defeat \
                storing a hash rather than the token.
                """),
        .field(
            "mcpOAuthGrants[].refreshExpiresAt",
            read: "mcp token list",
            writeNoCLI: """
                Moved forward by the token endpoint on every refresh-token rotation. \
                Revoke is the control for cutting a grant short.
                """),
        .field(
            "mcpOAuthGrants[].lastRefreshedAt",
            read: "mcp token list",
            writeNoCLI: """
                Stamped by the token endpoint when the refresh token rotates. Runtime \
                bookkeeping for the listing, not a setting.
                """),

        // MARK: Covered — jobs

        .field("jobs[].name", read: "job get", write: "job add"),
        .field("jobs[].workspace", read: "job get", write: "job add"),
        .field("jobs[].repo", read: "job get", write: "job add"),
        .field("jobs[].prompts", read: "job get", write: "job add"),
        .field("jobs[].schedule", read: "job get", write: "job add"),
        .field("jobs[].enabled", read: "job get", write: "job enable"),
        .field(
            "jobs[].id",
            read: "job get",
            writeNoCLI: """
                Server-assigned UUID, minted by `job add` and thereafter the handle \
                every other job verb takes. Not user-settable by design.
                """),
        .field(
            "jobs[].createdAt",
            read: "job get",
            writeNoCLI: """
                Stamped by the daemon when `job add` succeeds. Runtime provenance, \
                not a setting — there is nothing for a user to write here.
                """),
        .field("jobs[].timeZone", read: "job get", write: "job edit"),
        // Terminal or SDK runtime per job (crow#1633); `job add/edit --runtime`.
        .field("jobs[].agentRuntime", read: "job get", write: "job edit"),
        .field(
            "jobs[].shared",
            read: "job get",
            writeNoCLI: """
                Always false in config.json: a shared job lives in the shared jobs \
                repo, not here (ADR 0036). `job share` / `job unshare` move a job \
                between the two; there is no flag to flip in place.
                """),
        .field(
            "jobs[].sharedRecord.periodsFrom",
            read: "job get",
            writeNoCLI: """
                Set by the shared store when a job is shared and on each edit to its \
                schedule (ADR 0036), so periods count from there. Never in config.json; \
                `job edit --interval-seconds/--daily-at/--time-zone` moves it.
                """),
        .field(
            "jobs[].sharedRecord.editedBy",
            read: "job get",
            writeNoCLI: """
                Stamped by the shared store with the editing operator on every shared \
                edit (ADR 0036): a record of who changed the job, not a setting.
                """),
        .field(
            "jobs[].sharedRecord.editedOn",
            read: "job get",
            writeNoCLI: """
                Stamped by the shared store with the editing machine on every shared \
                edit (ADR 0036): a record, not a setting.
                """),
        .field(
            "jobs[].sharedRecord.editedAt",
            read: "job get",
            writeNoCLI: """
                Stamped by the shared store with the time of every shared edit \
                (ADR 0036): a record, not a setting.
                """),
        .field("sharedJobs.workspace", read: "job shared-repo get", write: "job shared-repo set"),
        .field("sharedJobs.repo", read: "job shared-repo get", write: "job shared-repo set"),
        .field(
            "jobs[].lastRunAt",
            read: "job get",
            writeNoCLI: """
                Scheduler bookkeeping, written when a job fires so a daemon restart \
                does not replay it. Not a setting; `job run` is how a user forces one.
                """),
        // Where a job runs (CROW-1606): `job add --manager` / `job edit
        // --manager` set a Manager target, `--repo` a repo one.
        .field("jobs[].target", read: "job get", write: "job add"),
        // The run history (CROW-1606): written by the scheduler as each run
        // lands, read with the job. Like `lastRunAt`, not a setting.
        .field("jobs[].runs[].at", read: "job get", writeNoCLI: jobRunHistoryWhy),
        .field("jobs[].runs[].outcome", read: "job get", writeNoCLI: jobRunHistoryWhy),
        .field("jobs[].runs[].sessionID", read: "job get", writeNoCLI: jobRunHistoryWhy),
        .field("jobs[].runs[].waitedSeconds", read: "job get", writeNoCLI: jobRunHistoryWhy),
        .field("jobs[].runs[].detail", read: "job get", writeNoCLI: jobRunHistoryWhy),
        .field("jobs[].runs[].manual", read: "job get", writeNoCLI: jobRunHistoryWhy),
        .field("jobs[].runs[].running", read: "job get", writeNoCLI: jobRunHistoryWhy),
        .field("jobs[].runs[].finishedAt", read: "job get", writeNoCLI: jobRunHistoryWhy),
        .field("jobs[].runs[].runStartedAt", read: "job get", writeNoCLI: jobRunHistoryWhy),
        .field("jobs[].runs[].repeated", read: "job get", writeNoCLI: jobRunHistoryWhy),
        // Read as `failing.since`.
        .field("jobs[].runs[].streakSince", read: "job get", writeNoCLI: jobRunHistoryWhy),

        // MARK: Covered — global defaults (CROW-810)

        .field("defaults.provider", read: "defaults get", write: "defaults set"),
        .field("defaults.cli", read: "defaults get", write: "defaults set"),
        .field("defaults.branchPrefix", read: "defaults get", write: "defaults set"),
        .field("defaults.excludeReviewRepos", read: "defaults get", write: "defaults set"),
        .field("defaults.excludeTicketRepos", read: "defaults get", write: "defaults set"),
        .field("defaults.ignoreReviewLabels", read: "defaults get", write: "defaults set"),
        .field("defaults.binaries", read: "defaults get", write: "defaults set"),
        .field("defaults.corveilAutoUpdate", read: "defaults get", write: "defaults set"),
        .field("defaults.corveilVersion", read: "defaults get", write: "defaults set"),
        // Default workspace tag for new extra Managers (CROW-1382). The per-call
        // override is `create-manager --workspace`; the tag itself lives on the
        // session (`get-session` / `list-sessions` report it), not in config.
        .field("defaults.managerWorkspace", read: "defaults get", write: "defaults set"),
        // The live-children cap `spawn-child` enforces (crow#1823).
        .field("defaults.maxLiveChildren", read: "defaults get", write: "defaults set"),
        // How often one child may add a line to its parent's child notices
        // (crow#1831).
        .field("defaults.childNoticeMinutes", read: "defaults get", write: "defaults set"),
        .field(
            "defaults.corveilAutoUpdateOptOut",
            noCLI: """
                Migration sentinel (CROW-1247). Distinguishes leftover \
                `corveilAutoUpdate: false` from #1228's default-off from a later \
                explicit opt-out. Written when the leftover adopt runs and as a \
                side effect of `crow defaults set --corveil-auto-update false` / \
                turning the Settings toggle off. Not a setting — there is no flag.
                """),
        .field(
            "defaults.excludeDirs",
            read: "defaults get",
            writeNoCLI: """
                Returned by `defaults get` but `defaults set` has no flag for it \
                (CROW-810 shipped seven of the nine fields writable; CROW-1210 added \
                two more writable fields). Directory-scan \
                exclusions for repo discovery; web Settings tab is still the only \
                way to change them.
                """),
        .field(
            "defaults.mirrorClaudeMCPToCodex",
            read: "defaults get",
            writeNoCLI: """
                Returned by `defaults get` but `defaults set` has no flag for it \
                (CROW-810 shipped seven of the nine fields writable; CROW-1210 added \
                two more writable fields). Whether Codex \
                sessions inherit Claude's MCP servers; web Settings tab only.
                """),

        // MARK: Covered — agent selection (CROW-811)

        .field("defaultAgentKind", read: "agents list", write: "agents set"),
        .field("agentsByKind", read: "agents list", write: "agents set"),
        // The SDK runtime flag (#1614): `agents list` prints the `sdk_runtime`
        // block; `agents set --sdk-runtime` / `--work-runtime` /
        // `--review-runtime` (crow#1635) / `--job-runtime` /
        // `--manager-runtime` (crow#1634) write it.
        .field("ciQueue.enabled", read: "ci-queue status", write: "ci-queue set"),
        .field("mergeTrain.actingRepos", read: "merge-train status", write: "merge-train set"),
        // Trial flags (crow#1810): `flag on` starts a trial (enabled, the two
        // dates), `flag off` clears it, and `flag verdict` writes the rest.
        .field("experiments[].enabled", read: "flag list", write: "flag on"),
        .field("experiments[].startedAt", read: "flag list", write: "flag on"),
        .field("experiments[].expiresAt", read: "flag list", write: "flag on"),
        .field("experiments[].verdict", read: "flag list", write: "flag verdict"),
        .field("experiments[].verdictAt", read: "flag list", write: "flag verdict"),
        .field("experiments[].verdictBy", read: "flag list", write: "flag verdict"),
        .field("experiments[].note", read: "flag list", write: "flag verdict"),
        // A new trial or `flag off` moves the current verdict here, so it is
        // still recorded in Corveil.
        .field("experiments[].earlierVerdicts[].startedAt", read: "flag list", write: "flag on"),
        .field("experiments[].earlierVerdicts[].expiresAt", read: "flag list", write: "flag on"),
        .field("experiments[].earlierVerdicts[].verdict", read: "flag list", write: "flag verdict"),
        .field("experiments[].earlierVerdicts[].verdictAt", read: "flag list", write: "flag verdict"),
        .field("experiments[].earlierVerdicts[].verdictBy", read: "flag list", write: "flag verdict"),
        .field("experiments[].earlierVerdicts[].note", read: "flag list", write: "flag verdict"),
        .field("sdkRuntime.enabled", read: "agents list", write: "agents set"),
        .field("sdkRuntime.byKind", read: "agents list", write: "agents set"),
        // Restart recovery (#1625): `agents set --sdk-continue-after-restart`.
        .field("sdkRuntime.continueAfterRestart", read: "agents list", write: "agents set"),
        // Prompt suggestions (#1734): `agents set --sdk-prompt-suggestions`.
        .field("sdkRuntime.promptSuggestions", read: "agents list", write: "agents set"),
        // OpenCode without asking (#2039): `agents set
        // --opencode-jobs-without-asking / --opencode-managers-without-asking`.
        .field("sdkRuntime.openCodeJobsWithoutAsking", read: "agents list", write: "agents set"),
        .field("sdkRuntime.openCodeManagersWithoutAsking", read: "agents list", write: "agents set"),

        // MARK: Workspaces — `crow workspace` (CROW-809)
        //
        // Every field below was exempt as "no CLI surface whatsoever" until these
        // verbs existed. `workspace get`/`list` read the block; `workspace add`
        // and `edit` write it. `cli` is the one exception: it is derived from
        // `provider` on every write rather than being separately settable.
        //
        // The per-workspace `gateway` is NOT here — it lives with the credential
        // rows above, is excluded from every `workspace-*` payload, and is
        // authored only by the local-only `gateway set`.

        .field("workspaces[].id", read: "workspace get", writeNoCLI: """
            Workspace identity, minted on `workspace add` and never rewritten: \
            `SettingsSecrets.preservingSecrets` matches stored gateways by it, so \
            an editable id would silently orphan a workspace's credential.
            """),
        .field("workspaces[].name", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].provider", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].cli", read: "workspace get", writeNoCLI: """
            Derived from `provider` (`gh`/`glab`) on every write and kept only for \
            config-file compatibility, so there is no flag to set it directly. \
            `WorkspaceRPC.applyPatch` re-derives it, which also repairs a stale \
            value written by an older build.
            """),
        .field("workspaces[].host", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].alwaysInclude", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].autoReviewRepos", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].excludeReviewRepos", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].mergeWithoutReviewRepos", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].selfReviewRepos", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].fullSendRepos", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].defaultMergeSetting", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].crossModelReview", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].holdMergeForSelfReview", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].customInstructions", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].reviewInstructions", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].reviewBlockingSeverities", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].taskProvider", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].jiraProjectKey", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].jiraJQL", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].jiraSite", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].jiraStatusMap", read: "workspace get", write: "workspace edit"),
        .field("workspaces[].sessionEnv", read: "workspace get", write: "workspace edit"),
        // Per-workspace session-log opt-in (CROW-1066; sole opt-in since
        // CROW-1070). Writable from the same surfaces as every other workspace
        // field — `workspace edit` over the socket, `set-config` from an
        // authenticated browser — because it only reuses a credential the workspace
        // already holds (its local-only gateway) and can't redirect the upload.
        .field("workspaces[].uploadSessionLogs", read: "workspace get", write: "workspace edit"),
        // Per-workspace override of `autoRespond.prUpdateStrategy` (CROW-1544).
        .field("workspaces[].prUpdateStrategy", read: "workspace get", write: "workspace edit"),

        // MARK: Automation toggles (web Settings tab + `crow automation`)

        // Covered since CROW-812 (#884): `crow automation get` reads every row
        // below and `crow automation set` patches them. Neither method is on
        // `RPCWebSocketHandler.localOnlyDenial`, so an authenticated remote
        // `/rpc` peer can write these fields too — deliberately, because that
        // same peer already reaches every one of them through the whole-blob
        // `set-config`, and the granular verb is the smaller surface
        // (`DaemonSecurityTests.settingsRPCsAreAllowedRemotely` pins it).
        // `remoteControlEnabled` is no exception to that: it decides whether
        // coding-agent sessions launch with `--rc` (claude.ai / mobile control),
        // not who may reach `crowd`.
        .field("remoteControlEnabled", read: "automation get", write: "automation set"),
        .field("managerAutoPermissionMode", read: "automation get", write: "automation set"),
        .field("jobsAutoPermissionMode", read: "automation get", write: "automation set"),
        .field("reviewAutoPermissionMode", read: "automation get", write: "automation set"),
        .field("coderViewAutoPermissionMode", read: "automation get", write: "automation set"),
        .field("attributionTrailers", read: "automation get", write: "automation set"),
        // Model id in Crow footers (CROW-1533); `crow attribution` reads it.
        .field("attributionModel", read: "automation get", write: "automation set"),
        .field("autoMergeWatcherEnabled", read: "automation get", write: "automation set"),
        .field("autoCreateWatcherEnabled", read: "automation get", write: "automation set"),
        .field("reviewInProgressLabelEnabled", read: "automation get", write: "automation set"),
        .field("autoRespond.respondToChangesRequested", read: "automation get", write: "automation set"),
        .field("autoRespond.respondToFailedChecks", read: "automation get", write: "automation set"),
        .field("autoRespond.autoRebaseAndResolveConflicts", read: "automation get", write: "automation set"),
        .field("autoRespond.autoReRequestReview", read: "automation get", write: "automation set"),
        // Rebase vs merge for behind/conflicting PRs (CROW-1544).
        .field("autoRespond.prUpdateStrategy", read: "automation get", write: "automation set"),
        // Old PRs go to /crow-catch-up instead of being rebased (crow#1811).
        .field("autoRespond.modernizeAfterDays", read: "automation get", write: "automation set"),
        // Context size + pre-expiry compaction (CROW-1493), the same tab and verbs.
        .field("contextCompaction.autoCompact", read: "automation get", write: "automation set"),
        .field("contextCompaction.minContextTokens", read: "automation get", write: "automation set"),
        .field("contextCompaction.idleMinutes", read: "automation get", write: "automation set"),
        // The backlog brief's auto kick-off (#1608), the same tab and verbs.
        .field("autoKickoff.enabled", read: "automation get", write: "automation set"),
        .field("autoKickoff.dailyLimit", read: "automation get", write: "automation set"),

        // Terminal wheel-scroll tuning (CROW-835), CLI-covered since CROW-1085.
        .field("terminal.wheelScrollLines", read: "terminal get", write: "terminal set"),
        .field("terminal.agentWheelNotches", read: "terminal get", write: "terminal set"),

        // MARK: Exempt — Jira credential

        .field(
            "jiraCredential.username",
            noCLI: """
                Jira REST account for the in-app status fetch (CROW-528). Carries a \
                credential, so any verb must be local-socket only like `crow gateway`; \
                today it is written in the web Settings tab only.
                """),
        .field(
            "jiraCredential.tokenRef",
            noCLI: """
                `op://` reference to the Jira API token — resolved on demand so the \
                secret never lands in config.json. Same local-only constraint as \
                `jiraCredential.username`; no verb exists yet.
                """),

        // MARK: Corveil connection — `crow corveil` (CROW-1118 model, CROW-1120 verbs)
        //
        // The whole `corveilConnection` block is authored only through the
        // local-only Connect (OAuth) flow and its CLI verbs, never `set-config` —
        // the same local-only constraint as `managerGateway` / `jiraCredential`.
        // The three OAuth token strings are additionally blanked by
        // `SettingsSecrets` on the way to a browser and restored on the way back,
        // so they never leave the machine and a web round-trip can't clear them.
        //
        // CROW-1120 gave the block its CLI surface: `corveil connect` writes the
        // identity + tokens, `corveil status` reads the non-secret health, `corveil
        // orgs` reads the per-org key metadata, and `corveil disconnect` clears it.
        // CROW-1121 adds the provisioning verbs: `corveil select-org` mints/reuses
        // the per-org gateway key (writing `orgKeys[].*` + the secret
        // `orgKeySecrets` value) and `corveil deselect-org` revokes it. The OAuth
        // token strings and the per-org key values stay read-exempt (a secret is
        // never read back, like `webAuth.hashB64`).

        .field("corveilConnection.baseURL", read: "corveil status", write: "corveil connect"),
        .field("corveilConnection.clientID", read: "corveil status", write: "corveil connect"),
        .field("corveilConnection.connectedUser.id", read: "corveil status", write: "corveil connect"),
        .field("corveilConnection.connectedUser.email", read: "corveil status", write: "corveil connect"),
        .field("corveilConnection.connectedUser.name", read: "corveil status", write: "corveil connect"),
        // `orgKeys[]` + `orgKeySecrets` name `corveil select-org` as the writer
        // (the primary path — mint/reuse a real backend key). `corveil
        // link-gateway` (CROW-1126) is a *second* writer: it adopts an existing
        // manual key into these same fields with an empty `keyID`. The ledger row
        // carries one `write:` string, so this comment is the honest record that a
        // second verb touches these fields.
        .field("corveilConnection.orgKeys[].orgID", read: "corveil orgs", write: "corveil select-org"),
        .field("corveilConnection.orgKeys[].orgName", read: "corveil orgs", write: "corveil select-org"),
        .field("corveilConnection.orgKeys[].keyID", read: "corveil orgs", write: "corveil select-org"),
        .field("corveilConnection.orgKeys[].keyPrefix", read: "corveil orgs", write: "corveil select-org"),
        .field("corveilConnection.orgKeys[].createdAt", read: "corveil orgs", write: "corveil select-org"),
        .field(
            "corveilConnection.orgKeySecrets",
            readNoCLI: """
                Per-org `sk-citadel-…` gateway-key values (secret), keyed by org id \
                (CROW-1121). Never read back by any surface — `corveil orgs` reports \
                the key metadata only, never the value — so exposing it would defeat \
                holding a spendable credential locally. Written by `corveil \
                select-org` (mint/reuse) and `corveil link-gateway` (adopt an \
                existing manual key, CROW-1126); blanked by `SettingsSecrets` for \
                transport.
                """,
            write: "corveil select-org"),
        .field(
            "corveilConnection.oauth.accessToken",
            readNoCLI: """
                User-scoped OAuth access token (secret). Never read back by any \
                surface — `corveil status` reports only that a token is present — so \
                exposing it would defeat holding a credential locally. Written by \
                `corveil connect` (the OAuth client's door, corveil/crow#1119).
                """,
            write: "corveil connect"),
        .field(
            "corveilConnection.oauth.refreshToken",
            readNoCLI: """
                OAuth refresh token (secret). Never read back — same reason as the \
                access token above; `corveil status` reports presence only. Written \
                by `corveil connect`, and blanked by `SettingsSecrets` for transport.
                """,
            write: "corveil connect"),
        .field(
            "corveilConnection.oauth.registrationAccessToken",
            readNoCLI: """
                RFC 7592 registration access token that manages Crow's own DCR client \
                (secret). Never read back by any surface; written by `corveil connect` \
                and stripped for transport by `SettingsSecrets`.
                """,
            write: "corveil connect"),
        .field(
            "corveilConnection.oauth.accessTokenExpiresAt",
            read: "corveil status",
            write: "corveil connect"),

        // Token health — server-computed by the background refresher (CROW-1125),
        // read via `corveil status`, never user-settable. The refresher owns these:
        // a reconnect resets them and each refresh tick updates them, so — like the
        // server-assigned `jobs[].lastRunAt` — they carry a write exemption while
        // staying readable.
        .field(
            "corveilConnection.health.lastRefreshAt",
            read: "corveil status",
            writeNoCLI: """
                When the background token refresher last succeeded (CROW-1125). \
                Stamped by the refresher on each successful renewal and reset on \
                reconnect; not user-settable — a manual write would misreport health.
                """),
        .field(
            "corveilConnection.health.lastRefreshError",
            read: "corveil status",
            writeNoCLI: """
                Why the last background token refresh failed (CROW-1125), or absent \
                after a success. A diagnostic the refresher owns and clears on the \
                next success; not something a user sets.
                """),
        .field(
            "corveilConnection.health.needsReconnect",
            read: "corveil status",
            writeNoCLI: """
                Whether the stored grant was definitively rejected (invalid_grant / \
                invalid_client) so the user must reconnect (CROW-1125). Latched by \
                the background refresher and cleared only by a reconnect; deriving it \
                is the refresher's job, not a CLI write.
                """),
    ]
}
