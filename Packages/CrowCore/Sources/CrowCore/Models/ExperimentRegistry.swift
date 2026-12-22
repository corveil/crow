import Foundation

/// Whether a trial flag is one switch for the whole machine, or can also be
/// set per session (crow#1810).
public enum ExperimentScope: String, Codable, Sendable, CaseIterable {
    /// One switch: `crow flag on|off <key>`. Sessions can't override it.
    case global
    /// The global switch, plus an override per session: `crow flag on|off
    /// <key> --session <uuid>`. The session's override wins when it has one.
    case perSession
}

/// One trial flag, defined in code (crow#1810).
///
/// A trial flag is a new behavior that runs for a week and then gets a
/// keep-or-kill verdict. Its definition lives here, so a misspelled key can't
/// be turned on and every gate reads a compile-checked constant; its state
/// (on, when it started, when it expires, the verdict) lives in
/// `AppConfig.experiments`, keyed by ``key``.
///
/// To add a flag, add a `static let` below and list it in
/// ``ExperimentRegistry/all``, then gate the behavior on
/// ``ExperimentFlags/isOn(_:session:in:)``. See `docs/trial-flags.md`.
public struct ExperimentSpec: Sendable, Equatable, Hashable, Identifiable {
    /// The flag's key, dotted by area: `threads.idlePark`. Never reused once
    /// shipped: a new trial of the same idea gets a new key.
    public let key: String
    /// One sentence: what turning it on changes.
    public let summary: String
    /// The GitHub handle that owns the trial and gives its verdict.
    public let owner: String
    /// What the trial reports against: the metric whose movement decides
    /// keep or kill (crow#1812 measures it).
    public let metric: String
    public let scope: ExperimentScope
    /// The `corveil/crow` issue that added the flag.
    public let issue: Int

    public var id: String { key }

    /// The issue that added the flag, as a URL.
    public var issueURL: String { "https://github.com/corveil/crow/issues/\(issue)" }

    public init(
        key: String, summary: String, owner: String, metric: String, scope: ExperimentScope, issue: Int
    ) {
        self.key = key
        self.summary = summary
        self.owner = owner
        self.metric = metric
        self.scope = scope
        self.issue = issue
    }
}

extension ExperimentSpec {
    /// Full-send / full-stop session merge modes, enforced by crowd against
    /// one shared merge gate (crow#1817). See ``SessionAutonomy`` and
    /// `MergeGate`.
    public static let sessionAutonomy = ExperimentSpec(
        key: "session.autonomy",
        summary: "Give each session a full-send or full-stop merge mode, enforced by crowd against one "
            + "shared merge gate; Merge PR follows the watcher's merge-without-review rule.",
        owner: "dgershman",
        metric: "Full-send PRs that merged without the operator reopening the session or reverting, and "
            + "full-stop sessions with no automated merge (target: all of them).",
        scope: .perSession,
        issue: 1817)

    /// The web sidebar's Working shelf and inbox order (crow#1819). A running
    /// session moves to a Working section and comes back to the top of its
    /// own section when it finishes, fails or needs you; Active, In Review
    /// and Reviews sort by `inbox_at`; and the status pills read Needs you,
    /// Plan ready, Failed, Unread and Working. Global: the sidebar is one
    /// view of every session, so a per-session override would split it.
    public static let threadsInbox = ExperimentSpec(
        key: "threads.inbox",
        summary: "The sidebar shelves running sessions under Working and brings each back to the top "
            + "of its section when it finishes, fails or needs you.",
        owner: "dhilgaertner",
        metric: "Operator response time to a \"needs you\" request: average minutes from an SDK "
            + "approval or question opening to its answer, before and during the trial",
        scope: .global,
        issue: 1819)

    /// Park an idle SDK session's runner (crow#1818). Each live runner keeps a
    /// Node process and a `claude` process, about 350 MB together, for as
    /// long as its session is open. With this on, crowd stops the runner of
    /// an open SDK session that has been idle for 10 minutes, records the
    /// park on the session, and starts a new runner on the same conversation
    /// for the next input that must reach the agent. Read by crowd's runner
    /// supervisor; a park already made wakes the same way with the flag off.
    public static let threadsIdlePark = ExperimentSpec(
        key: "threads.idlePark",
        summary: "Park an open SDK session's runner once it has been idle for 10 minutes, and resume its "
            + "conversation on the next message or Crow prompt.",
        owner: "dgershman",
        metric: "Resident memory of the SDK runners and their claude processes, against the number of open "
            + "SDK sessions (baseline: about 8.9 GB for 27 sessions, 2026-12-18), weighed against what a wake "
            + "costs: how long the runner takes to start (crowd's log) and the uncached input tokens of the "
            + "first turn after it",
        scope: .global,
        issue: 1818)

    /// Group sessions in the web sidebar by parent, by epic or by hand, under
    /// collapsible headings inside each status section (crow#1826). With it
    /// on, crowd places a session in its parent's group or its ticket's
    /// epic's group the first time it qualifies, and the sidebar draws the
    /// headings. Off, the sidebar is as before, and the groups and their
    /// members are kept for when it is on again. `crow group` works either
    /// way. Global, like `threads.inbox`: the sidebar is one view of every
    /// session.
    public static let threadsGroups = ExperimentSpec(
        key: "threads.groups",
        summary: "The sidebar groups sessions by parent, by epic or by hand, under collapsible headings "
            + "inside each section.",
        owner: "dhilgaertner",
        metric: "Sidebar rows on screen with groups collapsed, against open sessions",
        scope: .global,
        issue: 1826)
    /// Snooze a session until a time, and wake it early only when it needs
    /// the operator (crow#1828). A snoozed session moves to a folded Snoozed
    /// section of the sidebar, its SDK runner parks as soon as the park
    /// guards allow (crow#1818), and crowd ends the snooze when its time
    /// comes or something newer than the snooze needs the operator. Global:
    /// the sidebar is one view of every session. With it off,
    /// `snooze-session` and `unsnooze-session` refuse, the sidebar is as it
    /// was, and crowd ends any snooze left over.
    public static let threadsSnooze = ExperimentSpec(
        key: "threads.snooze",
        summary: "Snooze a session until a time; it hides in a Snoozed section, parks its runner, and wakes "
            + "early only for an approval, a question, a failed run, your message or a PR event you chose.",
        owner: "dhilgaertner",
        metric: "Snoozes a day, early wakes by reason, and noise wakes (the session snoozed again within 10 "
            + "minutes of waking), from crowd's [Snooze] log lines",
        scope: .global,
        issue: 1828)

    /// Record which session spawned each session, and send it with session
    /// logs to Corveil (crow#1820). Global: the switch is whether crowd
    /// records a parent at all, not a choice any one session makes.
    public static let threadsLineage = ExperimentSpec(
        key: "threads.lineage",
        summary: "Record which session spawned each new session (parent_session_id) and send it with session logs.",
        owner: "dhilgaertner",
        metric: "Share of sessions created from inside another session that record a parent",
        scope: .global,
        issue: 1820)

    /// Settle a session as done for now, and settle idle ones automatically
    /// (crow#1827). With this on, `crow settle-session` and the web row's
    /// Settle move a session to a collapsed Settled section and park its SDK
    /// runner, a new turn or request brings it back, and an open session with
    /// nothing pending settles itself after 7 idle days. Global: the sidebar
    /// is one view of every session, and auto-settle runs across all of them.
    public static let threadsSettle = ExperimentSpec(
        key: "threads.settle",
        summary: "Settle a session as done for now (a collapsed Settled section, its SDK runner parked) and "
            + "settle open sessions idle for 7 days on their own; any new turn or request brings one back.",
        owner: "dhilgaertner",
        metric: "Rows in the sidebar's Active, In Review and Reviews sections (open, unsettled sessions), "
            + "before and during the trial",
        scope: .global,
        issue: 1827)

    /// Let a session start a ticketless child session that owns its next PR
    /// (crow#1823): `crow spawn-child`, MCP `spawn_child`, and crowd's
    /// `spawn-child` RPC. Off, the RPC refuses and names this flag, and
    /// nothing else changes. Global: the spawn path exists for every session
    /// or for none. While on, a child records its parent whether or not
    /// ``threadsLineage`` is on, since the parent is what a child is.
    /// It also gates crow#1833: the PR-link pass offers a second PR a work
    /// session opened by hand a child (`pr-offer-list`, the Inbox card),
    /// `add-link --type pr` explains its skip, and
    /// `threads.children.autoAdopt` spawns without asking.
    public static let threadsChildren = ExperimentSpec(
        key: "threads.children",
        summary: "Let a session start a ticketless child session that owns its next PR (crow spawn-child), "
            + "so every PR a session opens gets its own session and its own babysitting.",
        owner: "dhilgaertner",
        metric: "Open PRs that a live session links as custom or has a worktree branch for, but that no "
            + "session holds as its pr link (target 0).",
        scope: .global,
        issue: 1823)

    /// The web UI's Catch up for an idle work session (crow#1829): an item in
    /// the work-session menu, and a button on a row idle 3 days or more. Both
    /// open a Manager that runs the bundled `crow-catch-up` skill on the
    /// session with `--session`, so nothing is sent into the idle session
    /// itself. The skill is installed, and works by name, either way; during
    /// the trial its DROP only proposes, and acts on the operator's yes.
    /// Global: the menu and the rows are one view of every session.
    public static let skillsCatchUp = ExperimentSpec(
        key: "skills.catchUp",
        summary: "Offer Catch up on idle work sessions (the session menu, and a button on rows idle 3 days or more): "
            + "a Manager checks whether the work still matters and proposes DROP or CONTINUE.",
        owner: "dhilgaertner",
        metric: "Share of catch-ups that propose DROP, and wrong drops: a proposed DROP the operator declines or "
            + "later reverses (target 0)",
        scope: .global,
        issue: 1829)

    /// Start a coding session from the web sidebar with no ticket and no
    /// Manager turn (crow#1834). With it on, a plain click on the sidebar's
    /// "+" opens a new-session draft (workspace, repo, prompt) instead of
    /// creating a Manager, and sending it calls `spawn-child` with no parent.
    /// A `spawn-child` with no parent passes on this flag as well as on
    /// ``threadsChildren``, so the draft needs only this one. Off, "+" is the
    /// New Manager it was. Global: the sidebar is one view for everyone.
    public static let threadsQuickSpawn = ExperimentSpec(
        key: "threads.quickSpawn",
        summary: "The sidebar's + opens a new-session draft: pick a repo, type what to do, and Enter starts a "
            + "ticketless work session on it with no Manager turn (Cmd+Enter starts it and opens another draft).",
        owner: "dhilgaertner",
        metric: "Ticketless sessions started per day, and the share of them that reach a PR.",
        scope: .global,
        issue: 1834)
}

/// Every trial flag this build of Crow knows (crow#1810).
///
/// `crow flag list`, Settings → Experimental → Trials and the control room
/// list these, and `crow flag on|off|verdict` refuse any other key. State for a
/// key not listed here (a flag a later build removed) stays in `config.json`
/// untouched and is ignored.
public enum ExperimentRegistry {
    /// The shipped flags. Each epic ticket that adds one lists it here.
    public static let all: [ExperimentSpec] = [
        .threadsInbox, .threadsIdlePark, .threadsLineage, .machinesIdentity, .machinesFleet, .sessionAutonomy,
        .threadsSettle, .threadsGroups, .threadsSnooze, .threadsChildren, .machinesDispatch, .skillsCatchUp,
        .threadsQuickSpawn,
        .machinesPicker,
    ]

    /// A flag for tests only: it is never in ``all``, so no build can turn it
    /// on. Tests pass it (or ``testSpecs``) wherever a registry is injected.
    public static let testSample = ExperimentSpec(
        key: "sample.trial",
        summary: "A test-only trial flag. It gates nothing.",
        owner: "dgershman",
        metric: "Nothing: it exists so tests have a registered flag.",
        scope: .perSession,
        issue: 1810)

    /// A global-scope companion to ``testSample``, for tests of the scope rule.
    public static let testGlobalSample = ExperimentSpec(
        key: "sample.globalTrial",
        summary: "A test-only global trial flag. It gates nothing.",
        owner: "dgershman",
        metric: "Nothing: it exists so tests have a global flag.",
        scope: .global,
        issue: 1810)

    /// The registry tests inject.
    public static let testSpecs: [ExperimentSpec] = [testSample, testGlobalSample]

    /// The spec registered under `key` in `specs`, or nil.
    public static func spec(_ key: String, in specs: [ExperimentSpec] = all) -> ExperimentSpec? {
        specs.first { $0.key == key }
    }

    /// Problems with a registry: a spec missing a key, summary, owner or
    /// metric, a key that isn't dotted words, a duplicate key, or an issue
    /// number that can't be one. Empty when the registry is sound.
    public static func problems(in specs: [ExperimentSpec]) -> [String] {
        var problems: [String] = []
        var seen: Set<String> = []
        for spec in specs {
            let name = spec.key.isEmpty ? "(no key)" : spec.key
            for (field, value) in [("key", spec.key), ("summary", spec.summary),
                                   ("owner", spec.owner), ("metric", spec.metric)]
            where value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                problems.append("\(name): no \(field)")
            }
            if !spec.key.isEmpty, !isValidKey(spec.key) {
                problems.append("\(name): the key must be dotted words, such as threads.idlePark")
            }
            if spec.owner.hasPrefix("@") {
                problems.append("\(name): the owner is a bare GitHub handle, without @")
            }
            if spec.issue <= 0 {
                problems.append("\(name): no issue")
            }
            if !seen.insert(spec.key).inserted {
                problems.append("\(name): the key is registered twice")
            }
        }
        return problems
    }

    /// `area.name` words: letters and digits, starting with a letter, joined
    /// by single dots, at least two of them.
    public static func isValidKey(_ key: String) -> Bool {
        let parts = key.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        return parts.allSatisfy { part in
            guard let first = part.first, first.isASCII, first.isLetter else { return false }
            return part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        }
    }
}

extension ExperimentSpec {
    /// crow#1821: register this machine with Corveil and tag uploads with it.
    ///
    /// While on, crowd sends a heartbeat every 30 s to each Corveil destination
    /// of the workspaces that upload session logs, and each transcript upload
    /// carries `machine_id`. The id itself (`machine.json`) exists either way.
    /// The `machines.*` flags that follow (sending a session to another
    /// machine, live session state, host resources) need this one on: they
    /// build on the registration it keeps alive.
    public static let machinesIdentity = ExperimentSpec(
        key: "machines.identity",
        summary: "Register this machine with Corveil (a heartbeat every 30 s) and tag uploaded session logs with its machine id.",
        owner: "dhilgaertner",
        metric: "Of the session-log uploads that carry a machine_id, the share Corveil links to a registered machine; and heartbeat failures per day.",
        scope: .global,
        issue: 1821)

    /// crow#1825: push each opted-in session's live state to Corveil, for its
    /// Crows page (the fleet view).
    ///
    /// While on, and while ``machinesIdentity`` is on too (the push needs the
    /// machine registered), crowd sends `PUT {base}/api/crow/machines/{id}/sessions`
    /// to each Corveil destination of the workspaces that upload session logs:
    /// within 15 s of a change, and every 5 minutes as a keep-alive. Only the
    /// sessions, decision pages and reviews of that destination's own
    /// workspaces go to it. ``FleetPush/isOn(in:)`` reads both flags.
    public static let machinesFleet = ExperimentSpec(
        key: "machines.fleet",
        summary: "Push each opted-in workspace's live sessions (activity, stuck reasons, what each waits on) "
            + "to Corveil's Crows page, within 15 s of a change. Needs machines.identity on.",
        owner: "dgershman",
        metric: "On how many days of the trial someone opened Corveil's Crows page.",
        scope: .global,
        issue: 1825)
}
