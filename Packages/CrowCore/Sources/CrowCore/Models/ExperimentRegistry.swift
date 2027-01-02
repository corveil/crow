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
    /// The flag's key, dotted by area: `ci.fullChip`. Never reused once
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
    /// Show on a session whether its PR has `ci:full`, how the suite is doing
    /// and where the PR stands in the CI queue (crow#2007). Read by crowd when
    /// it answers `list-sessions-live`: off, the row carries no `ci_full` and
    /// the web UI draws what it did before. Global: the sidebar is one view of
    /// every session.
    public static let ciFullChip = ExperimentSpec(
        key: "ci.fullChip",
        summary: "Show a CI chip in the session header and on its sidebar row: whether the PR has ci:full, how "
            + "its suite is doing, or where it waits in the CI queue and why.",
        owner: "dgershman",
        metric: "Times the operator opens GitHub or Settings, or asks a Manager, to find out whether a PR has "
            + "ci:full or why it is waiting (target: none).",
        scope: .global,
        issue: 2007)

    /// The merge train, planning only (crow#1978, ADR 0047). Read by crowd on
    /// every pass: on, it plans each branch update, `ci:full` and merge of the
    /// repo's Ship PRs and logs them beside what happens, and writes nothing to
    /// GitHub. Where the train acts is ``MergeTrainSettings``, not this flag.
    /// Global: one train per repo.
    public static let mergeTrainShadow = ExperimentSpec(
        key: "merge.trainShadow",
        summary: "Plan every branch update, ci:full and merge of each repo's Ship PRs as one merge train, and log "
            + "the plan beside what happens. It changes nothing on GitHub: crow merge-train set turns the train on "
            + "for a repo.",
        owner: "dhilgaertner",
        metric: "Full suites per merged PR in the plan (target: 1.5 or fewer), and planned merges the merge gate "
            + "would refuse (target: none), from crow merge-train compare.",
        scope: .global,
        issue: 1978)

    /// Approve a release on its card, and let crowd push the tag (crow#2018,
    /// ADR 0046). Read by crowd whenever it draws a card, takes an approval or
    /// is about to push. Off, the card only shows, nothing is approved and
    /// nothing is pushed, a push already counting down included. The same holds
    /// for running a failed release again, cancelling it, rolling it back, the
    /// lanes, what a release hands to the next one (crow#2019), and the clock of
    /// its later checks, with the sessions it starts (crow#2021). Global: a
    /// release has one card on every device.
    public static let releaseApprovals = ExperimentSpec(
        key: "release.approvals",
        summary: "Approve a release on its card (the recipe, its checks, the tag, its tests, filing what they find), "
            + "let crowd push the tag after a 10-second countdown, one release of a repo or lane at a time, and say there how to go "
            + "on when one fails. Crow also starts a session for a release's later checks on their day.",
        owner: "dhilgaertner",
        metric: "Of the releases tagged during the trial, the share tagged from the card (target: all), and tags at "
            + "a commit nobody approved (target: none), from crow release show.",
        scope: .global,
        issue: 2018)

    /// The Manager pill opens a list of what is open, not the primary Manager's
    /// conversation. The first version was the locked Manager's view
    /// (crow#1805), which went with `deterministicDispatch` in crow#1988. Read
    /// by the web UI alone, from `list-sessions`: how a link starts, and the
    /// session crowd opens when a start fails, are the same either way (ADR
    /// 0041, ADR 0048), and nothing is locked. Global: there is one pill.
    public static let managerOpenList = ExperimentSpec(
        key: "manager.openList",
        summary: "The sidebar's Manager opens a list of what is open: every open session, and each start that failed "
            + "with the session finishing it. Open conversation, on that page, still opens the Manager's chat.",
        owner: "dgershman",
        metric: "How often the operator opens the primary Manager's conversation to find out what is open or what "
            + "failed (target: never).",
        scope: .global,
        issue: 1805)

    /// Post a session's last reply to a webhook when its agent finishes (ADR
    /// 0054). Read by crowd at each finished turn: off, nothing is sent, and
    /// the webhooks and routes can still be set up. Global: one session is
    /// silenced with the route `off`, not with the flag.
    public static let sessionWebhooks = ExperimentSpec(
        key: "session.webhooks",
        summary: "When an agent finishes, crowd posts its last reply to the webhook chosen for the session, its repo, "
            + "its workspace or everything (Slack, Discord or any bot), and says when a session needs you. The agent is never told.",
        owner: "dgershman",
        metric: "Of the finished turns sent to a webhook, the share acted on from the chat they landed in rather "
            + "than muted or ignored (target: most), and deliveries that failed (target: none).",
        scope: .global,
        issue: 2079)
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
        .machinesIdentity, .machinesFleet, .machinesDispatch, .machinesPicker, .machinesTailnet, .machinesMap,
        .ciFullChip, .mergeTrainShadow, .releaseApprovals, .managerOpenList, .sessionWebhooks,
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
                problems.append("\(name): the key must be dotted words, such as ci.fullChip")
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

    /// The Machines page (#/machines, machines-map.js): this window, each of
    /// your machines and Corveil, with one wire per route. Read by the web UI
    /// alone, from `list-sessions`. It draws what the other `machines.*` flags
    /// already collect and turns none of them on. Global: it is one page.
    public static let machinesMap = ExperimentSpec(
        key: "machines.map",
        summary: "Show a Machines page in the sidebar: a map, or a list, of this window, your machines and Corveil, "
            + "how each reaches the others, and the sessions on each machine.",
        owner: "dhilgaertner",
        metric: "On how many days of the trial the operator opened it after the first (target: most), and how often "
            + "they had to open another machine's own page to find out whether it was up (target: none).",
        scope: .global,
        issue: 2122)
}
