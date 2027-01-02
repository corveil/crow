import CrowCore
import CrowIPC

/// Which `/rpc` requests must not overtake each other (#931).
///
/// Stated per method, never inferred. A rule derived from "does it carry a
/// `session_id`" would silently hand full concurrency to the next write that
/// happens to key on something else — `launch-agent` keys on `terminal_id` and
/// `job-run` on `job_id`, and both were already in the surface when this was
/// written. ``RPCLanePolicyTests`` gates the table against
/// `ParityLedger.rpcMethods`, so a new write method fails the build until
/// somebody decides its lane.
///
/// Reads are absent by design: they take no lane. Lanes order *writes to a
/// resource*; putting `get-pr-status` behind a `delete-session` on the same
/// session would trade the bug for a smaller one.
enum RPCLanePolicy {

    /// How a method's lane is derived.
    enum Rule: Sendable, Equatable {
        /// Serialize on this parameter's value. A request that omits it gets no
        /// lane — the handler rejects it as `invalidParams` anyway, and an
        /// "absent" bucket would serialize every malformed request against
        /// every other one.
        case on(String)
        /// Serialize on a fixed resource lane.
        case fixed(RPCDispatcher.Lane)
        /// No ordering constraint. Stated explicitly rather than by omission so
        /// the ledger gate can tell "decided" from "forgotten".
        case concurrent
    }

    static let rules: [String: Rule] = [
        // MARK: Sessions
        // A brand-new id has nothing to order against, and the append is one
        // synchronous MainActor block.
        "new-session": .concurrent,
        // One synchronous MainActor permutation of the session array, same
        // shape as `new-session`. The web client chains drops so two reorders
        // apply in gesture order; the actor still serializes the write if
        // they overlap.
        "reorder-manager": .concurrent,
        "rename-session": .on("session_id"),
        "select-session": .on("session_id"),
        // One MainActor write of the session's `lastVisitedAt` (#1621).
        "mark-session-visited": .on("session_id"),
        "set-status": .on("session_id"),
        "set-locked": .on("session_id"),
        "set-mcp-writes-blocked": .on("session_id"),
        "set-pinned": .on("session_id"),
        "delete-session": .on("session_id"),
        "handoff-agent": .on("session_id"),
        // Starts the session's SDK runner and sends its first prompt (#1622):
        // a second start for the same session waits, so it finds the runner
        // running and is refused instead of racing the first.
        "start-agent": .on("session_id"),
        // Stops one runtime and starts the other for the session; a second
        // switch, or a handoff, of the same session must wait for it.
        "set-runtime": .on("session_id"),

        // MARK: Lifecycle
        // `mark-issue-done` is the one that makes this mandatory: it awaits a
        // provider CLI call and *then* writes the session's status in a second
        // MainActor hop. Unlaned, a `complete-session` could land in that gap.
        "mark-in-review": .on("session_id"),
        "complete-session": .on("session_id"),
        "set-session-active": .on("session_id"),
        "mark-issue-done": .on("session_id"),
        "add-merge-label": .on("session_id"),
        "retry-auto-merge": .on("session_id"),
        // The merge setting, then the provider calls that bring its PR's labels
        // into line (crow#1977); and pushback's draft-and-retitle. A second
        // write to the same session waits, so a Ship can't land between a Hold
        // and its label coming off.
        "set-autonomy": .on("session_id"),
        "mark-wip": .on("session_id"),
        // crow#1828: one MainActor write of the session's snooze fields each.
        // A snooze and an unsnooze of one session apply in the order sent.
        "snooze-session": .on("session_id"),
        "unsnooze-session": .on("session_id"),

        // MARK: Web diagnostics
        // One locked append to a capped file (crow#1801); batches from two
        // tabs need no order between them.
        "web-diag": .concurrent,

        // MARK: Metadata & links
        "set-ticket": .on("session_id"),
        "set-goal": .on("session_id"),
        "add-link": .on("session_id"),
        "remove-link": .on("session_id"),
        "edit-link": .on("session_id"),
        // "Not separate work" on a second-PR offer (crow#1833): a write to the
        // session's dismissals, like a link edit.
        "pr-offer-dismiss": .on("session_id"),
        // One MainActor write of one card's dismissal.
        "inbox-dismiss": .on("id"),
        "transition-ticket": .on("session_id"),
        // Walks every session and transitions its ticket; two at once would
        // double every provider call.
        "resync-jira": .fixed(.tracker),

        // MARK: Worktrees
        "add-worktree": .on("session_id"),

        // MARK: Review clones
        // Removes files from the session's own clone. Two re-strips of one
        // clone would race on the same paths; different sessions never share
        // a clone.
        "review-restrip": .on("session_id"),

        // MARK: Terminals
        // Keyed on the session, not the terminal: these mutate the session's
        // terminal *list*. `send` in particular must never reorder — two lines
        // typed at one agent in the wrong order is a corrupt prompt.
        "new-terminal": .on("session_id"),
        "close-terminal": .on("session_id"),
        "recreate-terminal": .on("session_id"),
        "relaunch-agent": .on("session_id"),
        "rename-terminal": .on("session_id"),
        "send": .on("session_id"),
        // Presses keys in the session's agent pane, then may `send` a message:
        // the same lane as `send`, so the two never interleave (CROW-1512).
        "answer-question": .on("session_id"),
        // crow#1623: an approval and an interrupt for an SDK session reach its
        // runner in order with the session's messages and answers.
        "approve": .on("session_id"),
        "interrupt": .on("session_id"),
        // crow#1697: a task stop waits for its task's end (up to about 5 s),
        // so it takes no lane: a message sent meanwhile doesn't wait behind
        // it. Nothing it does needs ordering with the session's input (it
        // names a task, not the turn), and the supervisor still holds it
        // behind a runner start in flight.
        "stop-agent-task": .concurrent,
        // The SDK message queue and agent options (crow#1631): each changes
        // one session's queue or options, in the order they were asked.
        "queue-remove": .on("session_id"),
        "queue-send-now": .on("session_id"),
        "set-agent-options": .on("session_id"),
        // The operator types to a parked session. It answers at once, and the
        // supervisor orders the start with the session's input, so nothing
        // waits for it in a lane, a Stop least of all.
        "warm-agent": .concurrent,
        // Claude sign-in (crow#1616). One flow per account, so a start and a
        // sign-out for the same account run in the order sent; a start that
        // replaces a running flow can't interleave with it. A code and a
        // cancel are ordered on their flow.
        "claude-auth-login-start": .on("account"),
        "claude-auth-logout": .on("account"),
        "claude-auth-login-code": .on("flow_id"),
        "claude-auth-login-cancel": .on("flow_id"),
        // Noticing an AWS sign-in (crow#2014). A session's waits run in the
        // order sent; a check only asks, and joins an ask on its way. The
        // operator's profile and sign-in writes are ordered on the profile.
        "aws-check": .concurrent,
        "aws-wait": .on("session_id"),
        "aws-wait-cancel": .on("session_id"),
        "aws-profile-set": .on("name"),
        "aws-profile-remove": .on("name"),
        "aws-login-start": .on("profile"),
        "aws-login-cancel": .on("flow_id"),
        // These two carry only a `terminal_id`.
        "launch-agent": .on("terminal_id"),
        "retry-readiness": .on("terminal_id"),

        // MARK: Manager window + the tmux server it lives in
        // These create or destroy Manager windows, one at a time.
        "create-manager": .fixed(.manager),
        "restart-manager": .fixed(.manager),
        "restart-tmux-server": .fixed(.manager),
        "reload-tmux-config": .fixed(.manager),
        // No Manager is involved since crow#1988: `DeterministicDispatcher`
        // starts each ticket link once and answers `already_dispatching` for a
        // repeat. `wait` holds the call for as long as the setup takes: see
        // ``permit(for:)``.
        "work-on-issue": .concurrent,
        "batch-work-on-issues": .concurrent,

        // MARK: Host apps
        "open-in-vscode": .on("session_id"),
        "open-terminal": .on("session_id"),

        // MARK: Boards
        // `IssueTracker.refresh()` self-guards with `isRefreshing` and returns
        // early, which is the behaviour the web's manual-refresh path is written
        // against. Laning it would convert that early return into a wait and
        // make a timeout more likely, not less.
        "refresh-tickets": .concurrent,
        // Deterministic `/crow-workspace` (crow#1803): two starts of one
        // ticket wait for each other, so the second finds the first's worktree
        // and is refused instead of racing it to a second session. Different
        // tickets run side by side, as parallel `setup.sh` runs do.
        "start-work": .on("url"),
        // A ticketless child (crow#1823): two spawns from one parent wait for
        // each other, so the second sees the first's child against the cap.
        // A spawn with no parent takes no lane; the runner's path claims keep
        // two of them off one folder.
        "spawn-child": .on("parent_session_id"),
        "start-review": .fixed(.reviewKickoff),
        "batch-start-review": .fixed(.reviewKickoff),
        "quick-action": .on("session_id"),
        // `ScorecardRebuilder` is already single-flight: a second caller awaits
        // the in-flight run instead of starting one.
        "rebuild-scorecard": .concurrent,

        // MARK: config.json
        "set-config": .fixed(.config),
        "run-setup": .fixed(.config),
        "defaults-set": .fixed(.config),
        "agents-set": .fixed(.config),
        "automation-set": .fixed(.config),
        "telemetry-set": .fixed(.config),
        "cleanup-set": .fixed(.config),
        "ui-set": .fixed(.config),
        "terminal-set": .fixed(.config),
        "notifications-set": .fixed(.config),
        "notifications-add-sound": .fixed(.config),
        "notifications-remove-sound": .fixed(.config),
        // Push devices (ADR 0053) are their own file, and `WebPushService` is an
        // actor that saves each change before the next. A test waits on the
        // push services, so nothing should queue behind it.
        "push-device-add": .concurrent,
        "push-device-set": .concurrent,
        "push-device-remove": .concurrent,
        "push-test": .concurrent,
        // Webhooks (ADR 0054): the same, with `WebhookService`.
        "webhook-set": .concurrent,
        "webhook-remove": .concurrent,
        "webhook-route": .concurrent,
        "webhook-test": .concurrent,
        // Skin writes (CROW-1334) share the config lane: `default-*` and
        // `remove` write `webDefaultSkin`, and serializing the store writes with
        // them keeps a create racing a remove of the same id from interleaving.
        "skin-create": .fixed(.config),
        "skin-add": .fixed(.config),
        "skin-remove": .fixed(.config),
        "skin-default-set": .fixed(.config),
        "skin-default-clear": .fixed(.config),
        // The page registry (CROW-1712) is its own small file, not config.json.
        // `PageRegistry` serializes every read-modify-write under one lock, so
        // two registers can't lose each other's page without a lane.
        "page-register": .concurrent,
        "page-remove": .concurrent,
        // Release records (crow#2015): writes to one release apply in the
        // order they were sent. A plan asks git and GitHub first, so it takes
        // its release's lane and no other. `ReleaseStore`'s lock guards the
        // files themselves.
        "release-plan": .on("release"),
        "release-hold": .on("release"),
        "release-ask": .on("release"),
        "release-clear": .on("release"),
        "release-order": .on("release"),
        // Reads GitHub first, as a plan does (crow#2016).
        "release-watch": .on("release"),
        "release-read-add": .on("release"),
        "release-note": .on("release"),
        "release-approve": .on("release"),
        "release-tag-cancel": .on("release"),
        "release-stop": .on("release"),
        "release-choose": .on("release"),
        "release-close": .on("release"),
        "release-later-answer": .on("release"),
        "release-rollback": .on("release"),
        "release-recipe-set": .on("repo"),
        "release-version-url-allow": .on("repo"),
        "workspace-add": .fixed(.config),
        "workspace-edit": .fixed(.config),
        "workspace-remove": .fixed(.config),
        "gateway-set": .fixed(.config),
        "web-password-set": .fixed(.config),
        // ADR 0056: saves under the config lock, then waits for `tailscale` and
        // the new address, up to half a minute, so it must not hold the config
        // lane. `TailscaleServeService` runs one change at a time, each on what
        // is saved by then, so the last write wins.
        "tailscale-serve-set": .concurrent,
        "logsync-set": .fixed(.config),
        // MCP tokens live in config.json, so they share its lane — two concurrent
        // mints would otherwise read the same token array and one would lose its
        // append (CROW-1004).
        "mcp-token-mint": .fixed(.config),
        "mcp-token-revoke": .fixed(.config),
        // `publicURL` lives in config.json too (CROW-1705).
        "mcp-public-url-set": .fixed(.config),
        // Corveil connection writes (CROW-1120) — they write config.json, so they
        // share its lane. The two reads (`corveil-status`/`corveil-orgs`) take no
        // lane, like every other read.
        "corveil-connect": .fixed(.config),
        "corveil-disconnect": .fixed(.config),
        // Org provisioning (CROW-1121) mints/revokes a per-org key over the
        // network before its small config write, so it must NOT sit on `.config`
        // (a slow round-trip would park every Settings save). Keyed on the org so
        // two selects for one org can't double-mint, while different orgs and
        // config writes proceed in parallel; the config write itself is still
        // serialized by `ConfigStore.withConfigLock`. `corveil-list-orgs` is a
        // read and takes no lane.
        "corveil-select-org": .on("org_id"),
        "corveil-deselect-org": .on("org_id"),
        // Gateway migration (CROW-1126). `corveil-link-gateway` adopts an existing
        // key into the connection — a small, offline config write (no network), so
        // it shares the config lane. `corveil-detect-gateways` is a read and takes
        // no lane.
        "corveil-link-gateway": .fixed(.config),
        // crow#1821: writes `machine.json` in Application Support, not
        // config.json, under the identity store's own lock. Two label writes
        // need no order beyond that: the last one wins either way.
        "machine-set-label": .concurrent,
        // crow#1824: the opt-in lives in `machine.json` too. Approve and
        // decline are keyed on the run, so a double click claims it once;
        // `dispatch-send` queues a run in Corveil and touches nothing here.
        "machine-dispatch-set": .concurrent,
        "machine-dispatch-approve": .on("run_id"),
        "machine-dispatch-decline": .on("run_id"),
        "dispatch-send": .concurrent,
        // crow#1832: `machine.json` again, under the identity store's lock;
        // the last write wins either way.
        "machine-set": .concurrent,
        "machines-weight-set": .concurrent,
        "job-add": .fixed(.config),
        "job-edit": .fixed(.config),
        "job-enable": .fixed(.config),
        "job-disable": .fixed(.config),
        "job-delete": .fixed(.config),
        "job-duplicate": .fixed(.config),
        // Points config.json at a shared jobs repo, then fetches it once so the
        // reply can say whether it worked. Rare, so the fetch on the config lane
        // is acceptable.
        "job-shared-repo-set": .fixed(.config),
        "version-update-set": .fixed(.config),
        // MARK: CI queue controller (CROW-1787)
        // The on/off flag is `ciQueue.enabled` in config.json, so it shares the
        // config lane with the other `*-set` writers.
        "ci-queue-set": .fixed(.config),
        // Where the merge train acts (crow#1983): `mergeTrain.actingRepos`.
        "merge-train-set": .fixed(.config),
        // Operator actions read-modify-write the repo's queue file
        // (`.claude/ci-queues/{owner}-{name}.json`) and may call GitHub (let-run
        // re-reads the PR and adds `ci:full`). Keyed on the repo: two actions on
        // one queue never interleave, and a GitHub call never parks Settings saves.
        "ci-queue-control": .on("repo"),
        // MARK: Trial flags (crow#1810)
        // A trial's state is `experiments` in config.json, so both writers share
        // the config lane. `flag-set --session` writes one session's override
        // instead: one quick MainActor write, harmless behind a Settings save.
        "flag-set": .fixed(.config),
        "flag-verdict": .fixed(.config),
        // Long, user-initiated upload run — its own lane so it serializes against
        // itself (never two concurrent backfills) without blocking config writes
        // (CROW-1075).
        "backfill-upload": .fixed(.backfill),
        // Already single-flight: a second caller awaits the in-flight compare
        // instead of spawning another `gh auth token` subprocess + GitHub call.
        "version-update-check": .concurrent,

        // MARK: Corveil CLI binary (CROW-1011)
        // Both run `defaults.binaries["corveil"]` in a detached subprocess and
        // write nothing to config.json. `verify` orders nothing; `reinstall-skill`
        // writes the embedded skill files idempotently (same content each run) and
        // updates a MainActor warning, so two at once cannot corrupt state. Stated
        // concurrent rather than omitted, so the ledger gate can tell "decided"
        // from "forgotten" — these predate the gate and were the latter until
        // CROW-1120.
        "corveil-verify": .concurrent,
        "corveil-reinstall-skill": .concurrent,

        // MARK: Job runs
        // Not `.config`: these await a full worktree + tmux spawn, and parking
        // every settings write behind that would be a worse stall than the one
        // this change removes. Keyed on the job so one job cannot double-spawn.
        "job-run": .on("job_id"),
        "run-job": .on("job_id"),
        // Shared jobs (CROW-1607): each publishes to the shared repo over the
        // network before touching config.json, so keyed on the job rather than
        // parking every settings write behind a git push.
        "job-share": .on("job_id"),
        "job-unshare": .on("job_id"),

        // MARK: Scratch / pre-ticket ideas (CROW-1231)
        // New items have nothing to order against (same reasoning as
        // `new-session`). Mutations key on the item so two edits of one
        // cannot tear. Explore/work/talk type into a Manager (new, primary,
        // or the item's linked Manager), so they share the manager
        // lane with `create-manager` / `work-on-issue` / `send` — otherwise
        // a talk can interleave with sendToManager or work-on-issue and
        // corrupt the prompt. Ticket opens that same Manager (CROW-1289).
        "todo-add": .concurrent,
        "todo-edit": .on("todo_id"),
        "todo-delete": .on("todo_id"),
        "todo-done": .on("todo_id"),
        "todo-reopen": .on("todo_id"),
        "todo-park": .on("todo_id"),
        "todo-drop": .on("todo_id"),
        "todo-link": .on("todo_id"),
        "todo-explore": .fixed(.manager),
        "todo-ticket": .fixed(.manager),
        "todo-work": .fixed(.manager),
        "todo-talk": .fixed(.manager),

        // MARK: TUI form-factor recording (CROW-1255)
        "tui-record-start": .on("session_id"),
        "tui-record-hud": .on("session_id"),
        "tui-record-stop": .on("recording_id"),
        "tui-record-mark": .on("recording_id"),
        "tui-record-delete": .on("recording_id"),

        // MARK: Hooks
        // Never reaches `/rpc` — `RPCWebSocketHandler.localOnlyDenial` denies it
        // — but declared so the ledger gate stays complete rather than carrying
        // an exemption.
        "hook-event": .on("session_id"),
    ]

    /// Session starts answer only when the setup has finished, so they take
    /// their permit from a pool of their own. The rest of `work-on-issue`
    /// answers at once.
    static func permit(for request: JSONRPCRequest) -> RPCDispatcher.Permit {
        switch request.method {
        case "start-work", "spawn-child": .sessionStart
        case "work-on-issue": request.params?["wait"]?.boolValue == true ? .sessionStart : .ordinary
        default: .ordinary
        }
    }

    /// The lane for `request`, or `nil` when it may run concurrently with
    /// everything else on the connection.
    static func lane(for request: JSONRPCRequest) -> RPCDispatcher.Lane? {
        switch rules[request.method] ?? .concurrent {
        case .concurrent:
            return nil
        case .fixed(let lane):
            return lane
        case .on(let param):
            guard let value = request.params?[param]?.stringValue, !value.isEmpty else {
                return nil
            }
            return .param(name: param, value: value)
        }
    }
}
