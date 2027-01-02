import Foundation

/// A development session representing work on a ticket or feature.
public struct Session: Identifiable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var status: SessionStatus
    public var kind: SessionKind
    public var agentKind: AgentKind
    // How the agent runs: in a terminal (every session so far) or on the Agent
    // SDK (#1612). Defaults to `.terminal`; legacy rows and unknown values
    // decode as `.terminal`. Nothing writes `.sdk` yet (#1622, #1624).
    public var agentRuntime: AgentRuntime
    // The permission mode an SDK-runtime agent runs in (`plan`, `auto`, …),
    // set the first time its runner starts (D12: the mode the terminal launch
    // would use for this session kind) and changed per session after that
    // (crow#1618, #1631). Later starts resume in it. Nil until then, and for
    // every terminal session and every row written before this field existed.
    public var agentPermissionMode: String?
    // The model and effort an SDK-runtime agent runs with (crow#1631), chosen
    // in the SDK view's pickers or with `crow set-agent-options`. Nil means
    // the session kind's default, as its terminal launch would use (D12).
    // Reapplied whenever the runner starts, restarts or recovers. Decoded
    // tolerantly: a wrong-typed value reads as unset.
    public var agentModel: String?
    public var agentEffort: String?
    // The agent `agentModel` and `agentEffort` were chosen for (crow#1872).
    // A handoff changes `agentKind` and leaves them, so they apply only while
    // the session still runs that agent (``currentAgentModel``): a model
    // chosen for Codex is never sent to Claude Code, nor the reverse. Nil:
    // Claude Code, the only agent the SDK ran before this was recorded.
    public var agentOptionsAgentKind: AgentKind?
    // The messages the operator queued for an SDK session's next turns
    // (crow#1631). crowd holds them, so every browser shows the same queue
    // and a reload keeps it. Nil until something is queued; decoded
    // tolerantly, so a malformed queue reads as empty.
    public var agentQueue: AgentMessageQueueState?
    // When the operator last opened this session (#1621), set by
    // `mark-session-visited`. A run that completed after it is an unseen
    // completion (`unseen_completion` on SDK sessions). Nil until the first
    // visit, and for every row written before this field existed.
    public var lastVisitedAt: Date?
    // How often this session needed the operator (crow#1812): the touches
    // after its kickoff, other sessions' sends, and the "needs you" asks with
    // their waits. Recorded for SDK sessions only, by crowd's input route and
    // its event store. Nil until the first thing is counted, and for every row
    // written before this field existed. Decoded tolerantly: a malformed record
    // reads as none.
    public var attention: SessionAttention?
    // The prompts a scheduled job's SDK run sends, one turn each (crow#1633),
    // as the job held them when the run started. Kept on the session so a
    // `crow job edit` mid-run doesn't change a running run, and so a crowd
    // restart resumes delivery where it stopped. Nil for every other session,
    // and for terminal job runs. Decoded tolerantly: a wrong-typed value
    // reads as nil.
    public var jobPrompts: [String]?
    // The prompts a scheduled job's terminal run still has to send, after the
    // first, which launches the agent (crow#1987). Each leaves the list as it is
    // sent, so what waits survives a snooze with no end time and a crowd
    // restart, and a run with prompts left never reads as finished. Nil once all
    // are sent or the session is finished, and for every other session. Decoded
    // tolerantly.
    public var jobPromptsToSend: [String]?
    // Set by every runtime switch (crow#1624): the conversation moved between
    // the terminal and the SDK runtime, so a later terminal launch must resume
    // it by `harnessConversationID`, never with `--continue` (which skips
    // SDK-written conversations and could open a different one). Read by
    // `ClaudeCodeAgent.autoLaunchCommand`, so `relaunch-agent`, a crowd restart
    // and the crash-loop fallback all resume the same conversation. Defaults
    // to false; older rows and a wrong-typed value decode as false.
    public var resumeByID: Bool
    public var ticketURL: String?
    public var ticketTitle: String?
    public var ticketNumber: Int?
    public var provider: Provider?
    // Code-source provider, distinct from the task-source `provider`. Lets a
    // Corveil-tasked session use a GitHub or GitLab `CodeBackend` (ADR 0005,
    // CROW-414). `nil` means "follow `provider`"; callers resolve with
    // `session.codeProvider ?? session.provider`.
    public var codeProvider: Provider?
    public var createdAt: Date
    public var updatedAt: Date
    // Whether a review-kind session has had its initial `/crow-review-pr`
    // prompt dispatched. Gates the launchClaude prompt-vs-`--continue`
    // branch so completed reviews don't restart on app relaunch.
    public var reviewPromptDispatched: Bool
    // Head SHA of the PR at the time the review session was created. Used by
    // the kickoff guard as a fallback re-kick signal when a PR's head advances
    // without an explicit re-request (e.g. force-push) or before the
    // viewer-submitted-review signal is observed. Nil for non-review sessions
    // and for legacy persisted sessions predating this field (CROW-290).
    //
    // Deliberately NOT updated when a round is re-reviewed in place. This is a
    // *round boundary*, and the kickoff guard's whole job is to notice "the
    // head moved and nobody opened a new round". Advancing it on re-review
    // would disarm that fallback for the new head, so an agent that then
    // stalled without posting a verdict would leave the PR with nothing to
    // re-fire. For the *diff anchor* — "what should `git diff …HEAD` cover on
    // the next pass" — use `lastReRequestedHeadSha`, which is what the two
    // readers actually needed separately (CROW-945).
    public var lastReviewedHeadSha: String?
    // Head SHA the last in-place re-review was scoped from (CROW-945). Written
    // by the `reReview` quick action, which re-prompts the *existing* session
    // rather than starting a new round, so without it every repeat pass hands
    // the agent an ever-widening diff from round 1's head — more tokens, and
    // findings the agent already reported. Read only for prompt scoping, never
    // by the kickoff guard; see `lastReviewedHeadSha`. Nil until the first
    // in-place re-review, and for every session predating this field.
    public var lastReRequestedHeadSha: String?
    // Timestamp at which Crow enabled GitHub native auto-merge on the
    // linked PR (CROW-299). Non-nil means the one-shot enable has already
    // run; the auto-merge watcher skips this session on subsequent polls.
    public var autoMergeEnabledAt: Date?
    // Whether the user has locked this session to exempt it from the retention
    // cleanup reaper (CROW-569 shipped this as "pinned"; CROW-573 renamed the
    // metaphor to "lock"). Locked sessions are never auto-archived/deleted by
    // `cleanup.retentionHours` regardless of age. Applies to any session kind,
    // including scheduled `job` sessions (the motivating case). Defaults to
    // `false`; the decoder also reads the legacy `pinned` key so sessions locked
    // under CROW-569 stay locked after upgrade.
    public var locked: Bool
    // The operator's per-session opt-out from MCP writes that type into it
    // (CROW-1562, ADR 0019 "session writes over MCP" 3d): `send_prompt` and
    // `answer_question` refuse a session with this set. Deliberately not
    // `locked`, which means "keep it from the retention reaper": a session can
    // be kept and promptable, or blocked and reapable. Set only by
    // `set-mcp-writes-blocked` (the web UI and the CLI); no MCP tool can change
    // it, or one grant could unblock a session for another. Defaults to false.
    public var mcpWritesBlocked: Bool
    // Agent wall-clock lifecycle stamps (#692, ADR 0008 follow-up 4), recorded
    // from `SessionStart`/`SessionEnd` hook arrival. DISPLAY-ONLY context:
    // telemetry's `SessionAnalytics.activeTimeSeconds` is the authoritative
    // clock for all penalty normalization — never use `wallClockDuration` as a
    // grading denominator (an idle-overnight session must not launder its
    // compactions through an inflated denominator).
    // First `SessionStart` wins; resume/clear/compact starts don't move the origin.
    public var agentSessionStartedAt: Date?
    // Last `SessionEnd` wins; cleared by a new `SessionStart` so a resumed
    // agent never displays a stale finished duration.
    public var agentSessionEndedAt: Date?
    // Org goal/KPI this session's work ladders up to (#696, ADR 0008
    // follow-up 8, category C). V1 is deliberately user-driven: a free-text
    // tag set via `crow set-goal`. Inferring the goal from the ticket's
    // epic/parent link is deferred — the Jira backend now fetches the parent
    // key/summary so the data exists when inference lands. Nil (or blank)
    // means untagged: the alignment weight stays neutral.
    public var orgGoal: String?
    // Normalized priority of the linked ticket, set via `crow set-ticket
    // --priority` (#696). Captured once at set time — Jira-side priority
    // changes don't sync back yet (noted follow-up in ADR 0008). Nil for
    // sessions without a priority signal; the alignment weight treats nil
    // and `.unknown` identically as the neutral base.
    public var ticketPriority: TicketPriority?

    // PR author login for a `.review` session (e.g. "octocat"), captured at
    // review-creation from the PR itself. Lets the UI show "PR by @author" even
    // when the Reviews board (which otherwise carries the author) is empty. Nil
    // for non-review sessions and for legacy review sessions predating this
    // field (CROW-593).
    public var reviewAuthor: String?

    // Whether this work session was launched in explore mode (CROW-1149): same
    // worktree/session/terminal bootstrap as a build, but seeded with a
    // read/explain-only prompt — no edits, no PR, no board transition. Kept as
    // a tag on `.work` rather than a new `SessionKind` so agent resolution,
    // link matching, and cleanup stay on the existing work path. Defaults to
    // `false`; legacy sessions decode as not-explore.
    public var isExplore: Bool

    // Whether this work session runs an epic's cascade: it starts one child
    // session per sub-ticket, wave by wave, and opens no PR of its own. Crow
    // never links a PR to it by its ticket or branch, since a sub-ticket's PR
    // can name the epic. Defaults to `false`; legacy sessions decode as not.
    public var isCascade: Bool

    // Harness-native conversation id (Claude session UUID, Cursor chatId,
    // Codex thread id, …) captured from hook payloads when the agent starts
    // (CROW-1281). Cold-start Manager relaunch uses resume-by-id rather than
    // `--continue` / `resume --last`. Nil for sessions that have never emitted
    // a hook, legacy rows predating this field, and after agent handoff (the
    // prior agent's id is meaningless to the incoming harness).
    public var harnessConversationID: String?

    // Workspace an **extra** Manager was tagged with at creation (CROW-1382).
    // Picks the Manager's AI gateway (the workspace's, or none when it has
    // none — never `AppConfig.managerGateway`, CROW-1478) and opts its
    // transcripts into the workspace's `uploadSessionLogs`. Immutable once
    // created — there is no
    // re-tag verb. Every extra Manager created since CROW-1386 has one; nil on
    // an extra Manager means it predates that (the sidebar badges it
    // "untagged"). Nil is the only legal value for the primary Manager and for
    // every non-Manager session: read it through `managerWorkspaceTag`, never
    // directly.
    public var workspaceID: UUID?

    // Every harness conversation this session has run, oldest first.
    // `harnessConversationID` keeps only the latest, so a `/clear`, a resume
    // that mints a new id, or an agent handoff would otherwise orphan the
    // earlier one. Managers have recorded here since CROW-1382, so the
    // log-sync collector can ship each conversation's transcript; every other
    // kind since CROW-1476, so `get-session` / `list-sessions`
    // (`agent_conversations`) and `crow find-session` can map a conversation id
    // back to its session. Work sessions still upload per Crow session — only
    // Manager paths read this for log sync. Capped at
    // `conversationHistoryLimit`.
    public var harnessConversationHistory: [HarnessConversationRef]

    // The gateway the agent was last **launched** with, recorded when Crow
    // typed the launch line (CROW-1423, the recording indicator). Nil for a
    // session launched before this field existed. Base URL only — never a
    // header.
    public var launchedGateway: LaunchedGateway?

    // Per-session overrides of trial flags (crow#1810), keyed by flag key:
    // `crow flag on|off <key> --session <uuid>`. Read only through
    // `ExperimentFlags.isOn`, and only for flags whose scope is `perSession`;
    // an absent key follows the global state. Optional, because `StoreData`
    // decoding is all-or-nothing (ADR 0008, CROW-983): nil on every row
    // written before it existed, and a wrong-typed value reads as nil.
    public var experimentOverrides: [String: Bool]?

    // Who merges the session's PR: Ship, Ask me or Hold (crow#1977), where that
    // came from, and what crowd last knew of the PR's `crow:merge` label. Read
    // it through `SessionAutonomy.resolve`, which falls back to the setting a
    // session starts with. Nil until someone sets it or crowd first sees the
    // session's PR.
    public var mergeSetting: StoredMergeSetting? {
        didSet { autonomy = mergeSetting.map { LegacyMergeMode($0.mode) } }
    }

    // The setting whose contract (its seed) crowd last gave this session's
    // agent. crowd delivers the seed when the setting first applies or no
    // longer matches this, so the agent hears each one once.
    public var mergeSettingSeeded: SessionAutonomy? {
        didSet { autonomySeeded = mergeSettingSeeded.map(LegacyMergeMode.init) }
    }

    // crow#1817's keys for the two above, which builds before crow#1977 read.
    // Written so an older build that opens this store treats Ask me and Hold
    // as full-stop; read only when the new key is absent.
    private(set) var autonomy: LegacyMergeMode?
    private(set) var autonomySeeded: LegacyMergeMode?

    // When crowd parked this SDK session's idle runner (crow#1818): it stopped
    // the runner and its `claude` to free their memory, and the next input that
    // must reach the agent starts a new runner on the same conversation. Kept
    // here so a parked session still reads as parked after a crowd restart;
    // cleared once a runner starts. Read it through ``isAgentParked``. Nil on
    // every row written before it existed, and a wrong-typed value reads as
    // nil.
    public var agentParkedAt: Date?

    // When the SDK runtime's crash limit stopped this session and it stayed on
    // that runtime (crow#2037): an OpenCode session, or a review whose clone
    // can't be made safe for a terminal. Kept here so that a crowd restart
    // doesn't start it either; cleared once a runner starts. Read it through
    // ``isAgentCrashStopped``. Nil on every row written before it existed, and
    // a wrong-typed value reads as nil.
    public var agentCrashStoppedAt: Date?

    // The session's snooze (crow#1828): hidden from the sidebar's sections
    // until `snoozedUntil`, or until something that needs the operator happens
    // after `snoozedAt` (an approval, a question, a failed run, their own
    // message, or a PR event named in `snoozeWakeOn`). "Indefinitely" is
    // `SessionSnooze.indefiniteUntil`. When a snooze ends on its own,
    // `snoozedUntil` clears and `lastSnoozeWakeAt` / `lastSnoozeWakeReason`
    // record it; an operator's unsnooze records neither. Read through
    // ``isSnoozed``. All nil (and `snoozeWakeOn` empty) on every row written
    // before they existed; a wrong-typed value reads as unset, and an unknown
    // wake event is dropped.
    public var snoozedUntil: Date?
    public var snoozedAt: Date?
    public var snoozeWakeOn: [SnoozePRWake]
    public var lastSnoozeWakeAt: Date?
    public var lastSnoozeWakeReason: SnoozeWakeReason?
    // crow#1987. What already needed the operator when the session was
    // snoozed, each kind with its `SessionNeed.ids`, so only something new
    // wakes it (`SessionSnooze.newNeed`): nil on a snooze from before Crow kept
    // it. `snoozedForIdle` marks the snooze
    // Crow started itself after a week idle, which also ends when the session
    // works again. `snoozeEndedAt` is when the last snooze ended, however it
    // did: the week counts from there too. `snoozeHoldEndedAt` is the same for
    // a snooze that held the session (``isHeld``): a job run's time limit
    // counts from there. All tolerant, like the rest.
    public var snoozeKnownNeeds: [SessionNeedKind: [String]]?
    public var snoozedForIdle: Bool = false
    public var snoozeEndedAt: Date?
    public var snoozeHoldEndedAt: Date?

    // The session whose agent created this one (crow#1820): the Manager whose
    // `/crow-workspace` made a work session, the session that ran `crow
    // create-manager` or `crow start-review`, a stdio MCP caller's session.
    // Set once at creation, when the caller names a session that exists then
    // (`SessionLineage.parent`); never changed afterwards. Nil for sessions
    // the operator, the web UI or crowd's automations made, for every row
    // written before it existed, and for any read as a wrong type. Deleting
    // the parent leaves it in place: readers treat a parent that no longer
    // exists as none.
    public let parentSessionID: UUID?

    // Where the sidebar goes on from this session once its parent is deleted
    // (crow#2032): the nearest session above it that still exists.
    // `SessionLineage.remove` sets it as it takes the parent out, and again when
    // that one goes. For display only: child notices, the spawn cap and what a
    // parent waits for read ``parentSessionID``, and must not move to a
    // grandparent. Nil while the parent exists, when nothing above it does, for
    // every row written before it existed, and for any read as a wrong type.
    // Read it through ``nestingParentID``.
    public var familyParentID: UUID?

    // The key `new-session` was called with (crow#1935): one per setup.sh
    // attempt, so a repeat after a lost reply gets this session instead of a
    // second one. Stored, so it also holds when crowd restarted in between.
    // Set once at creation. Nil for every session created without one, for
    // every row written before it existed, and for any read as a wrong type.
    public let creationKey: UUID?

    // Whether crowd tells the parent about this child (crow#1831): a child
    // notice when its run ends, its PR merges or closes, or it opens a question
    // or an approval. Set once by `spawn-child` for a child it starts with a
    // parent: true by default, false with `--no-notify` (`notify: false`). Nil
    // for every other session, one that only records its parent included, for
    // every row written before it existed, and for any read as a wrong type:
    // those send no notices. Read it through ``notifiesParent``.
    public var notifyParent: Bool?

    // The Corveil dispatch run that started this session (crow#1824): the
    // `crow-session` worker run's id, and the Corveil user who asked for it
    // (`requested_by`, always this machine's owner). Set by crowd's dispatch
    // poller once the session exists, before it completes the run, so a run
    // delivered again finds the session and starts nothing. Nil for every
    // other session, for every row written before it existed, and for any
    // read as a wrong type.
    public var dispatchRunID: String?
    public var dispatchRequestedBy: String?

    // Second PRs (crow#1833). `prLinkSkips`: the URLs `add-link --type pr`
    // skipped because the session already had a PR, so the PR-link pass can
    // offer each one a child. `prOfferDismissals`: the PRs
    // (`owner/repo#number`, lowercased) the operator said aren't separate work,
    // never offered again for this session. Both bounded by
    // ``prOfferListLimit``; empty on every row written before they existed, and
    // a wrong-typed value reads as empty.
    public var prLinkSkips: [String]
    public var prOfferDismissals: [String]

    // Why this review ended without a verdict (crow#1921): its clone was
    // deleted under it. Crow completes the session when it sets this, so a new
    // round can start, and the row shows it as failed. Cleared when the
    // session is made active again. Nil on every other session.
    public var reviewFailure: String?
    /// Most conversations `harnessConversationHistory` keeps. Older entries
    /// drop off the front; a Manager that clears this often has long since
    /// shipped (or given up on) the early ones.
    public static let conversationHistoryLimit = 50

    /// How stale a conversation's `lastActiveAt` may get before the next hook
    /// for it moves it forward (CROW-1476). Hooks fire on every tool call, and
    /// each stamp is a store write, so activity is kept to the minute rather
    /// than to the hook.
    public static let conversationActivityResolution: TimeInterval = 60

    /// The workspace tag that is actually in force: `workspaceID` for an extra
    /// Manager, nil for the primary Manager and every other kind. The primary
    /// can never be tagged (CROW-1382), so a hand-edited store cannot route it
    /// through a workspace gateway either.
    public var managerWorkspaceTag: UUID? {
        guard kind == .manager, id != AppState.managerSessionID else { return nil }
        return workspaceID
    }

    /// Whether crowd sends this session's parent child notices (crow#1831): a
    /// child `spawn-child` started with a parent, and without `--no-notify`.
    public var notifiesParent: Bool { parentSessionID != nil && notifyParent == true }

    /// Whether `spawn-child` started this session under a parent (crow#1831):
    /// it stored `notifyParent`, true or false. Stopping or archiving a parent
    /// `--with-children` reaches these only, not a session that only records
    /// its parent (`start-work`, `new-session`, `create-manager` …), nor a
    /// child spawned before notices existed.
    public var isSpawnedChild: Bool { parentSessionID != nil && notifyParent != nil }

    /// The next session up in the sidebar's nesting (crow#2032): the parent, or
    /// once that is deleted, the nearest session above it that still exists.
    /// Names a deleted session when none does.
    public var nestingParentID: UUID? { familyParentID ?? parentSessionID }

    /// Whether this session is a Manager (orchestration) session. Managers run
    /// their agent in the devRoot and never move through the ticket lifecycle:
    /// Crow finds no PR or ticket for one, and nothing completes, archives or
    /// deletes it but the operator. One with a `.pr` link is that PR's session
    /// for its status, merge setting and merging (crow#2089), but Crow never
    /// prompts it about the PR by itself. One without has no merge setting.
    public var isManager: Bool { kind == .manager }

    /// Whether crowd parked this SDK session's idle runner (crow#1818) and the
    /// session is still open: it reads as idle, not exited, and any input that
    /// must reach its agent, Crow's own prompts included, starts a new runner
    /// on the same conversation. A completed or archived session keeps the
    /// rules it had before parking existed, whatever ``agentParkedAt`` says,
    /// and so does one moved back to the terminal runtime.
    public var isAgentParked: Bool {
        agentParkedAt != nil && agentRuntime == .sdk && status != .completed && status != .archived
    }

    /// Whether the operator's typing may start this session's agent before
    /// they send: only one crowd parked (so Crow ran it here, and nothing but
    /// the wait ended it), with a conversation its agent resumes (so its hooks
    /// and MCP servers have started here before). Not one the operator put
    /// aside, whose runner goes at once, nor one the crash limit stopped.
    public var agentStartsWhileTyping: Bool {
        isAgentParked && [.active, .inReview].contains(status) && !isSnoozed && !isAgentCrashStopped
            && harnessConversationID?.isEmpty == false
    }

    /// Whether the crash limit stopped this SDK session's agent (crow#2037).
    /// Until a message from the operator, or from another session, starts it,
    /// Crow doesn't: restart recovery leaves it, and Crow's own messages wait.
    /// It holds in any status, since a completed session's runner starts for
    /// messages too, and not on the terminal runtime.
    public var isAgentCrashStopped: Bool { agentCrashStoppedAt != nil && agentRuntime == .sdk }

    /// Whether the session is snoozed (crow#1828): hidden until
    /// ``snoozedUntil`` or a wake event.
    public var isSnoozed: Bool { snoozedUntil != nil }

    /// Whether the operator set the session aside with no end time, which
    /// `paused` used to say (crow#1987). Crow then starts no work in it by
    /// itself: it doesn't continue a turn a runner's exit cut short, doesn't
    /// drive its job run, and leaves its PR off the CI queue and the merge
    /// train. A snooze until a time, and the one Crow makes after a week idle,
    /// only move the session to Later.
    public var isHeld: Bool {
        guard let snoozedUntil, !snoozedForIdle, SessionSnooze.isOpen(self) else { return false }
        return SessionSnooze.isIndefinite(snoozedUntil)
    }

    /// Whether a snooze ended on its own (``lastSnoozeWakeAt``) after the
    /// operator last opened the session: the sidebar's Woke pill (crow#1828).
    public var snoozeWokeUnseen: Bool {
        guard !isSnoozed, let woke = lastSnoozeWakeAt else { return false }
        return woke > (lastVisitedAt ?? .distantPast)
    }

    /// Short label for the session's ticket badge/chip, or `nil` when no ticket
    /// is attached. Jira tickets have no standalone numeric id, so prefer the
    /// validated key (`MAXX-6859`) parsed from the browse URL; otherwise fall
    /// back to `Issue #<number>` (GitHub/GitLab) or a bare `Issue` when only a
    /// URL is known. Keeps the sidebar badge from vanishing on Jira sessions,
    /// which carry `ticketURL`/`ticketTitle` but a nil `ticketNumber` (CROW-463).
    public var ticketBadgeLabel: String? {
        if let url = ticketURL, Validation.isJiraSpec(url), let key = Validation.jiraKey(from: url) {
            return key
        }
        if let num = ticketNumber { return "Issue #\(num)" }
        if ticketURL != nil { return "Issue" }
        return nil
    }

    /// Ticket URL Crow treats as "this session's ticket": `ticketURL` from
    /// `set-ticket`, falling back to the first `.ticket` add-link row so the
    /// two stores cannot diverge (CROW-1244). Blank strings do not count.
    public func effectiveTicketURL(from links: [SessionLink]) -> String? {
        if let url = ticketURL?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
            return url
        }
        guard let raw = links.first(where: { $0.linkType == .ticket && !$0.isSecondary })?.url else { return nil }
        let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return url.isEmpty ? nil : url
    }

    /// Copy the first `.ticket` add-link row into `ticketURL` (and provider /
    /// number when those are also unset) so `set-ticket` and `add-link --type
    /// ticket` cannot stay diverged (CROW-1244). Does not overwrite an existing
    /// `ticketURL`. Returns whether any field changed.
    @discardableResult
    public mutating func adoptTicketMetadataFromLinks(_ links: [SessionLink]) -> Bool {
        if let existing = ticketURL?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
            return false
        }
        guard let url = effectiveTicketURL(from: links) else { return false }
        ticketURL = url
        if provider == nil {
            provider = Validation.detectProviderFromURL(url)
        }
        if ticketNumber == nil {
            ticketNumber = Validation.issueNumber(fromTicketURL: url)
        }
        return true
    }

    /// Wall-clock span from first `SessionStart` to last `SessionEnd`, or `nil`
    /// while the session is open-ended (no end yet, non-Claude agents that never
    /// send `SessionEnd`, or clock skew putting the end before the start).
    /// DISPLAY-ONLY per ADR 0008: `SessionAnalytics.activeTimeSeconds` is the
    /// authoritative clock for penalty normalization, never this.
    public var wallClockDuration: TimeInterval? {
        guard let start = agentSessionStartedAt, let end = agentSessionEndedAt,
              end >= start else { return nil }
        return end.timeIntervalSince(start)
    }

    /// Alignment weight for this session's work (#696, ADR 0008 follow-up 8):
    /// the value the future v2 multiplicative score consumes (follow-up 11 —
    /// nothing combines it into a live score yet). Derived from the ticket
    /// priority and the org-goal tag via ``AlignmentWeight``; untagged
    /// sessions compute exactly `AlignmentWeight.neutral` (1.0). A blank or
    /// whitespace-only `orgGoal` counts as untagged, so an empty tag can't
    /// buy the on-goal multiplier.
    public var alignmentWeight: Double {
        let goal = (orgGoal ?? "").trimmingCharacters(in: .whitespaces)
        return AlignmentWeight.weight(priority: ticketPriority, hasOrgGoal: !goal.isEmpty)
    }

    /// Stamp a `SessionStart` hook arrival. The first start is the origin and
    /// is never moved (SessionStart also fires on resume/clear/compact); any
    /// stale end is cleared so a running agent reads as open-ended again.
    public mutating func recordAgentSessionStart(at date: Date = Date()) {
        if agentSessionStartedAt == nil { agentSessionStartedAt = date }
        agentSessionEndedAt = nil
    }

    /// Stamp a `SessionEnd` hook arrival. Latest end wins.
    public mutating func recordAgentSessionEnd(at date: Date = Date()) {
        agentSessionEndedAt = date
    }

    /// Persist a harness-native conversation id from a hook payload. Latest
    /// non-empty id wins so a `/clear` (new Claude session) is what reboot
    /// resumes. The id also goes into `harnessConversationHistory`, stamped
    /// with when it was first and last seen (CROW-1476). Returns whether
    /// anything the store keeps changed: a new current id, a new history entry,
    /// or a `lastActiveAt` more than ``conversationActivityResolution`` old.
    @discardableResult
    public mutating func recordHarnessConversationID(_ raw: String, at now: Date = Date()) -> Bool {
        guard let sanitized = HarnessConversationID.sanitize(raw, rejecting: id) else { return false }
        var changed = false
        if harnessConversationID != sanitized {
            harnessConversationID = sanitized
            changed = true
        }
        let ref = HarnessConversationRef(agentKind: agentKind, id: sanitized)
        if let i = harnessConversationHistory.firstIndex(of: ref) {
            // An entry from before CROW-1476 has no stamps. Its start is
            // unknown (it ran before now), so only `lastActiveAt` is filled in.
            let last = harnessConversationHistory[i].lastActiveAt
            if last.map({ now.timeIntervalSince($0) >= Self.conversationActivityResolution }) ?? true {
                harnessConversationHistory[i].lastActiveAt = now
                changed = true
            }
        } else {
            harnessConversationHistory.append(
                HarnessConversationRef(agentKind: agentKind, id: sanitized, startedAt: now, lastActiveAt: now))
            let overflow = harnessConversationHistory.count - Self.conversationHistoryLimit
            if overflow > 0 { harnessConversationHistory.removeFirst(overflow) }
            changed = true
        }
        return changed
    }

    /// ``recordHarnessConversationID(_:at:)`` for an id an SDK runner of
    /// `harness` reports. Nothing, and false, when this session runs another
    /// agent now (``sdkHarness``): the runner outlived an agent change, and
    /// the next start would resume its id with the wrong harness (crow#1875).
    @discardableResult
    public mutating func recordHarnessConversationID(
        _ raw: String, from harness: AgentRuntimeHarness, at now: Date = Date()
    ) -> Bool {
        guard sdkHarness == harness else { return false }
        return recordHarnessConversationID(raw, at: now)
    }

    /// ``recordHarnessConversationID(_:at:)`` for an id a hook reports
    /// (`hook-event`, CROW-1281). Nothing, and false:
    /// - when the hook names an agent (`agent`, as Codex's do) the session
    ///   doesn't run now;
    /// - on the SDK runtime, for any id but the session's current one. There
    ///   the runner's `session.started` sets the conversation, again after a
    ///   `/clear` (``recordHarnessConversationID(_:from:at:)``, checked
    ///   against the runner's agent), so a hook only refreshes its activity.
    ///   A runner that outlived the session's agent change keeps firing
    ///   Crow's hooks until it is replaced, and its id must never come back
    ///   (crow#1875).
    @discardableResult
    public mutating func recordHookConversationID(
        _ raw: String, agent: AgentKind? = nil, at now: Date = Date()
    ) -> Bool {
        if let agent, agent != agentKind { return false }
        if agentRuntime == .sdk {
            guard let current = harnessConversationID,
                  HarnessConversationID.sanitize(raw, rejecting: id) == current else { return false }
        }
        return recordHarnessConversationID(raw, at: now)
    }

    /// Every agent conversation this session has run, oldest first: the
    /// recorded history plus the current id when the history predates it (a
    /// session whose last hook fired before its kind recorded history). The
    /// appended current id carries no timestamps.
    public var agentConversations: [HarnessConversationRef] {
        var refs = harnessConversationHistory
        if let current = harnessConversationID, !refs.contains(where: { $0.id == current }) {
            refs.append(HarnessConversationRef(agentKind: agentKind, id: current))
        }
        return refs
    }

    /// Change this session's coding agent. The prior harness conversation id
    /// belongs to the outgoing CLI and must not be passed to the incoming one
    /// (`claude --resume <cursor-chatId>` — CROW-1281, ADR 0011). Returns
    /// whether anything changed.
    @discardableResult
    public mutating func applyAgentKind(_ kind: AgentKind) -> Bool {
        guard agentKind != kind else { return false }
        agentKind = kind
        harnessConversationID = nil
        return true
    }

    /// The SDK runtime harness this session's agent runs on, nil for an
    /// agent the SDK runtime doesn't run. A runner of another harness is one
    /// that outlived an agent change (the primary Manager's setting,
    /// crow#1875): its conversation id isn't this session's to resume.
    public var sdkHarness: AgentRuntimeHarness? { AgentRuntimeHarness(agent: agentKind) }

    /// Whether ``agentModel`` and ``agentEffort`` were chosen for the agent
    /// this session runs now (crow#1872): not after a handoff to another.
    public var agentOptionsAreCurrent: Bool { (agentOptionsAgentKind ?? .claudeCode) == agentKind }

    /// The model chosen for this session's agent (crow#1631), nil for its
    /// default: none was chosen, or it was chosen for another agent before a
    /// handoff (crow#1872). What a start sends and the pickers show.
    public var currentAgentModel: String? { agentOptionsAreCurrent ? agentModel : nil }

    /// The effort chosen for this session's agent, as ``currentAgentModel``.
    public var currentAgentEffort: String? { agentOptionsAreCurrent ? agentEffort : nil }

    /// Choose a model and effort for this session's agent (crow#1631). Nil
    /// leaves one as it is; empty goes back to the default. Values chosen for
    /// another agent are dropped first, so none comes back under this one
    /// (crow#1872).
    public mutating func chooseAgentOptions(model: String?, effort: String?) {
        if !agentOptionsAreCurrent {
            agentModel = nil
            agentEffort = nil
        }
        agentOptionsAgentKind = agentKind
        if let model { agentModel = model.isEmpty ? nil : model }
        if let effort { agentEffort = effort.isEmpty ? nil : effort }
    }

    /// Stop resuming the current harness conversation, so the next launch
    /// starts a new one. It stays in ``harnessConversationHistory`` (and so in
    /// ``agentConversations``) and on disk. Returns whether there was one.
    /// Used when a primary Manager moves to a folder its harness can't resume
    /// the conversation from (crow#1348).
    @discardableResult
    public mutating func setAsideHarnessConversation() -> Bool {
        guard let current = harnessConversationID else { return false }
        if !harnessConversationHistory.contains(where: { $0.id == current }) {
            harnessConversationHistory.append(HarnessConversationRef(agentKind: agentKind, id: current))
            let overflow = harnessConversationHistory.count - Self.conversationHistoryLimit
            if overflow > 0 { harnessConversationHistory.removeFirst(overflow) }
        }
        harnessConversationID = nil
        return true
    }

    public init(
        id: UUID = UUID(),
        name: String,
        status: SessionStatus = .active,
        kind: SessionKind = .work,
        agentKind: AgentKind = .claudeCode,
        agentRuntime: AgentRuntime = .terminal,
        agentPermissionMode: String? = nil,
        agentModel: String? = nil,
        agentEffort: String? = nil,
        agentQueue: AgentMessageQueueState? = nil,
        lastVisitedAt: Date? = nil,
        attention: SessionAttention? = nil,
        jobPrompts: [String]? = nil,
        resumeByID: Bool = false,
        ticketURL: String? = nil,
        ticketTitle: String? = nil,
        ticketNumber: Int? = nil,
        provider: Provider? = nil,
        codeProvider: Provider? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        reviewPromptDispatched: Bool = false,
        lastReviewedHeadSha: String? = nil,
        lastReRequestedHeadSha: String? = nil,
        autoMergeEnabledAt: Date? = nil,
        locked: Bool = false,
        mcpWritesBlocked: Bool = false,
        agentSessionStartedAt: Date? = nil,
        agentSessionEndedAt: Date? = nil,
        orgGoal: String? = nil,
        ticketPriority: TicketPriority? = nil,
        reviewAuthor: String? = nil,
        isExplore: Bool = false,
        isCascade: Bool = false,
        harnessConversationID: String? = nil,
        workspaceID: UUID? = nil,
        harnessConversationHistory: [HarnessConversationRef] = [],
        launchedGateway: LaunchedGateway? = nil,
        experimentOverrides: [String: Bool]? = nil,
        mergeSetting: StoredMergeSetting? = nil,
        mergeSettingSeeded: SessionAutonomy? = nil,
        agentParkedAt: Date? = nil,
        agentCrashStoppedAt: Date? = nil,
        snoozedUntil: Date? = nil,
        snoozedAt: Date? = nil,
        snoozeWakeOn: [SnoozePRWake] = [],
        lastSnoozeWakeAt: Date? = nil,
        lastSnoozeWakeReason: SnoozeWakeReason? = nil,
        parentSessionID: UUID? = nil,
        familyParentID: UUID? = nil,
        creationKey: UUID? = nil,
        notifyParent: Bool? = nil,
        dispatchRunID: String? = nil,
        dispatchRequestedBy: String? = nil,
        prLinkSkips: [String] = [],
        prOfferDismissals: [String] = [],
        reviewFailure: String? = nil
    ) {
        self.id = id
        self.name = name
        self.status = status
        self.kind = kind
        self.agentKind = agentKind
        self.agentRuntime = agentRuntime
        self.agentPermissionMode = agentPermissionMode
        self.agentModel = agentModel
        self.agentEffort = agentEffort
        self.agentQueue = agentQueue
        self.lastVisitedAt = lastVisitedAt
        self.attention = attention
        self.jobPrompts = jobPrompts
        self.resumeByID = resumeByID
        self.ticketURL = ticketURL
        self.ticketTitle = ticketTitle
        self.ticketNumber = ticketNumber
        self.provider = provider
        self.codeProvider = codeProvider
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.reviewPromptDispatched = reviewPromptDispatched
        self.lastReviewedHeadSha = lastReviewedHeadSha
        self.lastReRequestedHeadSha = lastReRequestedHeadSha
        self.autoMergeEnabledAt = autoMergeEnabledAt
        self.locked = locked
        self.mcpWritesBlocked = mcpWritesBlocked
        self.agentSessionStartedAt = agentSessionStartedAt
        self.agentSessionEndedAt = agentSessionEndedAt
        self.orgGoal = orgGoal
        self.ticketPriority = ticketPriority
        self.reviewAuthor = reviewAuthor
        self.isExplore = isExplore
        self.isCascade = isCascade
        self.harnessConversationID = harnessConversationID
        self.workspaceID = workspaceID
        self.harnessConversationHistory = harnessConversationHistory
        self.launchedGateway = launchedGateway
        self.experimentOverrides = experimentOverrides
        self.mergeSetting = mergeSetting
        self.mergeSettingSeeded = mergeSettingSeeded
        self.autonomy = mergeSetting.map { LegacyMergeMode($0.mode) }
        self.autonomySeeded = mergeSettingSeeded.map(LegacyMergeMode.init)
        self.agentParkedAt = agentParkedAt
        self.agentCrashStoppedAt = agentCrashStoppedAt
        self.snoozedUntil = snoozedUntil
        self.snoozedAt = snoozedAt
        self.snoozeWakeOn = snoozeWakeOn
        self.lastSnoozeWakeAt = lastSnoozeWakeAt
        self.lastSnoozeWakeReason = lastSnoozeWakeReason
        self.parentSessionID = parentSessionID
        self.familyParentID = familyParentID
        self.creationKey = creationKey
        self.notifyParent = notifyParent
        self.dispatchRunID = dispatchRunID
        self.dispatchRequestedBy = dispatchRequestedBy
        self.prLinkSkips = prLinkSkips
        self.prOfferDismissals = prOfferDismissals
        self.reviewFailure = reviewFailure
    }

    /// Parse a GitHub PR URL (`https://github.com/<owner>/<repo>/pull/<number>`)
    /// into its components. Returns `nil` if the URL is malformed. Shared by
    /// `SessionService.createReviewSession` and the kickoff-dedup helpers on
    /// `AppState`; keep here so callers don't reinvent the same parser.
    public static func parseReviewPR(url: String) -> (owner: String, repo: String, number: Int)? {
        let components = url.split(separator: "/")
        guard components.count >= 5,
              let number = Int(components.last ?? "") else { return nil }
        let owner = String(components[components.count - 4])
        let repo = String(components[components.count - 3])
        return (owner, repo, number)
    }

    // Backward-compatible decoding: default `kind`, `agentKind`, and
    // `reviewPromptDispatched` when missing from older persisted data.
    // `reviewPromptDispatched` defaults to `true` so existing review sessions
    // don't re-trigger their prompt on first launch after upgrade (CROW-224).
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        status = try container.decode(SessionStatus.self, forKey: .status)
        kind = try container.decodeIfPresent(SessionKind.self, forKey: .kind) ?? .work
        agentKind = try container.decodeIfPresent(AgentKind.self, forKey: .agentKind) ?? .claudeCode
        // `AgentRuntime` maps an unknown value to `.terminal` itself.
        agentRuntime = try container.decodeIfPresent(AgentRuntime.self, forKey: .agentRuntime) ?? .terminal
        // Tolerant like `agentRuntime`: a wrong-typed value reads as unset.
        agentPermissionMode = (try? container.decodeIfPresent(String.self, forKey: .agentPermissionMode)) ?? nil
        agentModel = (try? container.decodeIfPresent(String.self, forKey: .agentModel)) ?? nil
        agentEffort = (try? container.decodeIfPresent(String.self, forKey: .agentEffort)) ?? nil
        agentOptionsAgentKind = (try? container.decodeIfPresent(AgentKind.self, forKey: .agentOptionsAgentKind)) ?? nil
        agentQueue = (try? container.decodeIfPresent(AgentMessageQueueState.self, forKey: .agentQueue)) ?? nil
        // Tolerant too: a wrong-typed value reads as never visited.
        lastVisitedAt = (try? container.decodeIfPresent(Date.self, forKey: .lastVisitedAt)) ?? nil
        attention = (try? container.decodeIfPresent(SessionAttention.self, forKey: .attention)) ?? nil
        jobPrompts = (try? container.decodeIfPresent([String].self, forKey: .jobPrompts)) ?? nil
        jobPromptsToSend = (try? container.decodeIfPresent([String].self, forKey: .jobPromptsToSend)) ?? nil

        resumeByID = (try? container.decodeIfPresent(Bool.self, forKey: .resumeByID)) ?? nil ?? false
        ticketURL = try container.decodeIfPresent(String.self, forKey: .ticketURL)
        ticketTitle = try container.decodeIfPresent(String.self, forKey: .ticketTitle)
        ticketNumber = try container.decodeIfPresent(Int.self, forKey: .ticketNumber)
        provider = try container.decodeIfPresent(Provider.self, forKey: .provider)
        codeProvider = try container.decodeIfPresent(Provider.self, forKey: .codeProvider)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        reviewPromptDispatched = try container.decodeIfPresent(Bool.self, forKey: .reviewPromptDispatched) ?? true
        lastReviewedHeadSha = try container.decodeIfPresent(String.self, forKey: .lastReviewedHeadSha)
        lastReRequestedHeadSha = try container.decodeIfPresent(String.self, forKey: .lastReRequestedHeadSha)
        autoMergeEnabledAt = try container.decodeIfPresent(Date.self, forKey: .autoMergeEnabledAt)
        agentSessionStartedAt = try container.decodeIfPresent(Date.self, forKey: .agentSessionStartedAt)
        agentSessionEndedAt = try container.decodeIfPresent(Date.self, forKey: .agentSessionEndedAt)
        orgGoal = try container.decodeIfPresent(String.self, forKey: .orgGoal)
        ticketPriority = try container.decodeIfPresent(TicketPriority.self, forKey: .ticketPriority)
        reviewAuthor = try container.decodeIfPresent(String.self, forKey: .reviewAuthor)
        isExplore = try container.decodeIfPresent(Bool.self, forKey: .isExplore) ?? false
        isCascade = try container.decodeIfPresent(Bool.self, forKey: .isCascade) ?? false
        harnessConversationID = try container.decodeIfPresent(String.self, forKey: .harnessConversationID)
        workspaceID = try container.decodeIfPresent(UUID.self, forKey: .workspaceID)
        harnessConversationHistory = try container.decodeIfPresent(
            [HarnessConversationRef].self, forKey: .harnessConversationHistory) ?? []
        launchedGateway = try container.decodeIfPresent(LaunchedGateway.self, forKey: .launchedGateway)
        experimentOverrides = (try? container.decodeIfPresent([String: Bool].self, forKey: .experimentOverrides)) ?? nil
        // The setting, else crow#1817's mode, which someone chose (crow#1977).
        // Tolerant: an unknown value reads as unset, not as a lost session.
        let legacyMode = (try? container.decodeIfPresent(LegacyMergeMode.self, forKey: .autonomy)) ?? nil
        let setting = (try? container.decodeIfPresent(StoredMergeSetting.self, forKey: .mergeSetting)) ?? nil
            ?? legacyMode.map { StoredMergeSetting(mode: $0.setting, source: .set) }
        mergeSetting = setting
        autonomy = setting.map { LegacyMergeMode($0.mode) }
        let legacySeed = (try? container.decodeIfPresent(LegacyMergeMode.self, forKey: .autonomySeeded)) ?? nil
        let seeded = (try? container.decodeIfPresent(SessionAutonomy.self, forKey: .mergeSettingSeeded)) ?? nil
            ?? legacySeed?.setting
        mergeSettingSeeded = seeded
        autonomySeeded = seeded.map(LegacyMergeMode.init)
        agentParkedAt = (try? container.decodeIfPresent(Date.self, forKey: .agentParkedAt)) ?? nil
        agentCrashStoppedAt = (try? container.decodeIfPresent(Date.self, forKey: .agentCrashStoppedAt)) ?? nil
        // Tolerant (crow#1828): a wrong type reads as unset, and an unknown
        // wake event (one a later build added) is dropped.
        snoozedUntil = (try? container.decodeIfPresent(Date.self, forKey: .snoozedUntil)) ?? nil
        snoozedAt = (try? container.decodeIfPresent(Date.self, forKey: .snoozedAt)) ?? nil
        snoozeWakeOn = ((try? container.decodeIfPresent([String].self, forKey: .snoozeWakeOn)) ?? nil ?? [])
            .compactMap(SnoozePRWake.init(rawValue:))
        lastSnoozeWakeAt = (try? container.decodeIfPresent(Date.self, forKey: .lastSnoozeWakeAt)) ?? nil
        lastSnoozeWakeReason = ((try? container.decodeIfPresent(String.self, forKey: .lastSnoozeWakeReason)) ?? nil)
            .flatMap(SnoozeWakeReason.init(rawValue:))
        snoozeKnownNeeds = ((try? container.decodeIfPresent([String: [String]].self, forKey: .snoozeKnownNeeds)) ?? nil)
            .map { known in
                Dictionary(uniqueKeysWithValues: known.compactMap { word, ids in
                    SessionNeedKind(rawValue: word).map { ($0, ids) }
                })
            }
        snoozedForIdle = (try? container.decodeIfPresent(Bool.self, forKey: .snoozedForIdle)) ?? nil ?? false
        snoozeEndedAt = (try? container.decodeIfPresent(Date.self, forKey: .snoozeEndedAt)) ?? nil
        snoozeHoldEndedAt = (try? container.decodeIfPresent(Date.self, forKey: .snoozeHoldEndedAt)) ?? nil
        // Tolerant: absent or a wrong type reads as no parent (crow#1820).
        parentSessionID = (try? container.decodeIfPresent(UUID.self, forKey: .parentSessionID)) ?? nil
        // Tolerant: absent or a wrong type reads as none (crow#2032).
        familyParentID = (try? container.decodeIfPresent(UUID.self, forKey: .familyParentID)) ?? nil
        // Tolerant: absent or a wrong type reads as no key (crow#1935).
        creationKey = (try? container.decodeIfPresent(UUID.self, forKey: .creationKey)) ?? nil
        // Tolerant: absent or a wrong type reads as no notices (crow#1831).
        notifyParent = (try? container.decodeIfPresent(Bool.self, forKey: .notifyParent)) ?? nil
        // Tolerant: absent or a wrong type reads as not dispatched (crow#1824).
        dispatchRunID = (try? container.decodeIfPresent(String.self, forKey: .dispatchRunID)) ?? nil
        dispatchRequestedBy = (try? container.decodeIfPresent(String.self, forKey: .dispatchRequestedBy)) ?? nil
        // Tolerant: absent or a wrong type reads as empty (crow#1833).
        prLinkSkips = ((try? container.decodeIfPresent([String].self, forKey: .prLinkSkips)) ?? nil) ?? []
        prOfferDismissals = ((try? container.decodeIfPresent([String].self, forKey: .prOfferDismissals)) ?? nil) ?? []
        // Tolerant: absent or a wrong type reads as not failed (crow#1921).
        reviewFailure = (try? container.decodeIfPresent(String.self, forKey: .reviewFailure)) ?? nil
        mcpWritesBlocked = try container.decodeIfPresent(Bool.self, forKey: .mcpWritesBlocked) ?? false
        // CROW-573 renamed `pinned` → `locked`. Prefer the new key, but fall
        // back to the legacy `pinned` key so sessions locked under CROW-569
        // remain locked after upgrade.
        if let locked = try container.decodeIfPresent(Bool.self, forKey: .locked) {
            self.locked = locked
        } else {
            let legacy = try? decoder.container(keyedBy: LegacyCodingKeys.self)
            self.locked = (try? legacy?.decodeIfPresent(Bool.self, forKey: .pinned)) ?? nil ?? false
        }
    }

    /// Legacy coding keys for fields renamed after they shipped. Used only by
    /// the decoder to read older persisted data; the synthesized encoder always
    /// writes the current key names.
    private enum LegacyCodingKeys: String, CodingKey {
        case pinned
    }
}

/// One harness conversation a session ran: which CLI wrote it and that CLI's
/// own conversation id (CROW-1382). The kind travels with the id because a
/// handoff changes `Session.agentKind` but the earlier transcript is still the
/// earlier harness's file.
///
/// `startedAt` / `lastActiveAt` (CROW-1476) are when Crow first and most
/// recently saw a hook carrying this id, the latter to within
/// ``Session/conversationActivityResolution``. Both are nil on an entry
/// recorded before they existed. They are metadata, not identity: two refs
/// are equal (and hash alike) when the kind and id match.
public struct HarnessConversationRef: Codable, Sendable, Equatable, Hashable {
    public var agentKind: AgentKind
    public var id: String
    public var startedAt: Date?
    public var lastActiveAt: Date?

    public init(agentKind: AgentKind, id: String, startedAt: Date? = nil, lastActiveAt: Date? = nil) {
        self.agentKind = agentKind
        self.id = id
        self.startedAt = startedAt
        self.lastActiveAt = lastActiveAt
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agentKind == rhs.agentKind && lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(agentKind)
        hasher.combine(id)
    }
}
