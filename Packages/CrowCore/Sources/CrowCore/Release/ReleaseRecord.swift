import Foundation

/// One release: one repo, one version, one commit (crow#2015, ADR 0046).
///
/// `crowd` keeps it in Application Support (`ReleaseStore`). `crow release`
/// writes the plan, the holds, the questions and the order. `ReleaseWatcher`
/// writes `watch`, `run` and `live` (crow#2016). The operator's approvals come
/// from its card, and `ReleaseTagger` writes the actions (crow#2018).
///
/// A field added later must be optional, or raise ``currentSchema``: an older
/// `crowd` refuses a newer schema and leaves the file alone. One an older
/// `crowd` mustn't lose when it saves belongs in ``neededSchema`` too.
public struct ReleaseRecord: Codable, Equatable, Sendable {
    public static let currentSchema = 4

    public var schema: Int
    /// `owner/name`, lowercased.
    public var repo: String
    /// The tag, as it will be pushed.
    public var version: String
    /// The full SHA this release ships.
    public var commit: String
    public var createdAt: Date
    /// When the changes were last listed.
    public var plannedAt: Date

    /// Where the list of changes starts: the last tag, or what `--since` named.
    public var since: String
    public var sinceCommit: String
    /// Whether `--since` named the start. Planning again then keeps it, and
    /// looks for the last tag otherwise.
    public var sinceChosen: Bool
    public var changes: [ReleaseChange]

    public var holds: [ReleaseHold]
    public var questions: [ReleaseQuestion]
    /// The releases that must be live before this one may be tagged, as
    /// `owner/name@version`.
    public var after: [String]
    /// The version of the repo's recipe this plan was made with; nil when it
    /// had none.
    public var recipeVersion: Int?

    public var approvals: [ReleaseApproval]
    public var actions: [ReleaseAction]
    /// The GitHub Actions run the tag started.
    public var run: ReleaseRun?
    /// Set once this version was seen live (or published, with no deploy).
    public var live: ReleaseLive?
    /// What Crow saw since the plan; nil until its first look.
    public var watch: ReleaseWatch?
    /// The read-only checks it needs, and which came after the plan; nil in a
    /// record from before they were kept.
    public var reads: [ReleaseRead]?
    /// The risky changes, the checks and the baselines, as the session found
    /// them (crow#2017); nil in a record from before they were kept.
    public var notes: [ReleaseNote]?
    public var tests: [ReleaseTest]
    /// The checks that wait for a date (crow#2021).
    public var later: [ReleaseLater]?
    /// What the tests turned up, to be filed as issues (crow#2018).
    public var findings: [ReleaseFinding]?
    /// Set while the operator has stopped this release from its card (crow#2018).
    public var stopped: ReleaseStop?
    /// What the session still has to be told about it (crow#2018).
    public var messages: [ReleaseMessage]?
    /// What the operator chose after a failure, or while Crow couldn't tell
    /// (crow#2019).
    public var choices: [ReleaseChoice]?
    /// The commands that would roll it back, as the session wrote them (crow#2019).
    public var rollback: ReleaseRollback?
    /// Set once the operator closed it without testing (crow#2019), or Crow did
    /// because every check had passed (crow#2021).
    public var closed: ReleaseClosed?
    /// Set once a later version was tagged and took over its open tests (crow#2019).
    public var replaced: ReleaseReplaced?
    /// What the tests left in production, until it is cleaned up (crow#2019).
    public var objects: [ReleaseObject]?
    /// The hours in which it mustn't be tagged (crow#2019).
    public var noTag: ReleaseNoTagHours?

    /// The Crow session that works on it.
    public var session: String?
    /// The release's page on claude.ai.
    public var page: String?

    public init(
        id: ReleaseID, commit: String, createdAt: Date, since: String, sinceCommit: String, sinceChosen: Bool = false,
        changes: [ReleaseChange], recipeVersion: Int? = nil, session: String? = nil, page: String? = nil
    ) {
        schema = 1
        repo = id.repo
        version = id.version
        self.commit = commit
        self.createdAt = createdAt
        plannedAt = createdAt
        self.since = since
        self.sinceCommit = sinceCommit
        self.sinceChosen = sinceChosen
        self.changes = changes
        holds = []
        questions = []
        after = []
        self.recipeVersion = recipeVersion
        approvals = []
        actions = []
        tests = []
        self.session = session
        self.page = page
    }

    public var id: String { "\(repo)@\(version)" }

    /// The oldest schema that keeps all of this record: 1, unless it holds
    /// what the operator approved or stopped. A `crowd` from before crow#2018
    /// would drop that when it saved the record, and forget a push. One from
    /// before crow#2019 would forget what was chosen after a failure, and what
    /// was handed on. One from before crow#2021 would forget the later checks.
    public var neededSchema: Int {
        if later != nil || closed?.tested != nil { return 4 }
        let recovered = choices != nil || rollback != nil || closed != nil || replaced != nil || objects != nil || noTag != nil
            || stopped?.movedTo != nil || actions.contains { $0.kind != ReleaseAction.tag }
            || holds.contains { $0.from != nil || $0.movedTo != nil }
            || questions.contains { $0.from != nil || $0.movedTo != nil }
            || tests.contains { $0.from != nil || $0.movedTo != nil }
        if recovered { return 3 }
        let plain = approvals.isEmpty && actions.isEmpty && findings == nil && stopped == nil && messages == nil
            && !tests.contains { $0.effects != nil || $0.does != nil || $0.approval != nil || $0.unapproved != nil }
        return plain ? 1 : 2
    }

    public var openHolds: [ReleaseHold] { holds.filter { $0.cleared == nil && $0.movedTo == nil } }
    public var openLater: [ReleaseLater] { (later ?? []).filter(\.isOpen) }
    public var openQuestions: [ReleaseQuestion] { questions.filter { $0.cleared == nil && $0.movedTo == nil } }

    /// The change `text` names: `#123` or `123` for a pull request, or a
    /// commit's SHA, at least 7 characters of it.
    public func change(named text: String) -> ReleaseChange? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let number = text.hasPrefix("#") ? String(text.dropFirst()) : text
        if let pr = Int(number), let change = changes.first(where: { $0.pr == pr }) { return change }
        guard text.count >= 7 else { return nil }
        let matches = changes.filter { $0.commits.contains { $0.hasPrefix(text) } }
        return matches.count == 1 ? matches[0] : nil
    }

    enum CodingKeys: String, CodingKey {
        case schema, repo, version, commit, createdAt = "created_at", plannedAt = "planned_at"
        case since, sinceCommit = "since_commit", sinceChosen = "since_chosen", changes, holds, questions, after
        case recipeVersion = "recipe_version", approvals, actions, run, live, watch, reads, notes, tests, later, findings
        case stopped, messages, choices, rollback, closed, replaced, objects, noTag = "no_tag", session, page
    }
}

/// One thing a release ships: a merged pull request, or a commit that came
/// from none.
public struct ReleaseChange: Codable, Equatable, Sendable {
    /// `#123`, or the first 12 characters of a direct commit.
    public var id: String
    public var pr: Int?
    public var title: String
    public var url: String?
    public var author: String?
    public var mergedAt: Date?
    /// Its commits on the first-parent history, oldest first. A pull request
    /// that was rebased onto the branch has several.
    public var commits: [String]

    public init(
        pr: Int?, title: String, url: String? = nil, author: String? = nil, mergedAt: Date? = nil, commits: [String]
    ) {
        id = pr.map { "#\($0)" } ?? String((commits.first ?? "").prefix(12))
        self.pr = pr
        self.title = title
        self.url = url
        self.author = author
        self.mergedAt = mergedAt
        self.commits = commits
    }

    enum CodingKeys: String, CodingKey {
        case id, pr, title, url, author, mergedAt = "merged_at", commits
    }
}

/// How and when a hold or a question ended.
public struct ReleaseCleared: Codable, Equatable, Sendable {
    public var at: Date
    /// The session the command ran in; nil outside one.
    public var session: String?
    /// The answer to a question, or why a hold ended.
    public var note: String?

    public init(at: Date, session: String?, note: String?) {
        self.at = at
        self.session = session
        self.note = note
    }
}

/// Says this release must not be tagged. It blocks the whole release, even
/// when it names one change: a pinned commit can't leave a change out.
public struct ReleaseHold: Codable, Equatable, Sendable {
    /// `h1`, `h2`, … in this release.
    public var id: String
    /// The ``ReleaseChange/id`` it is about; nil for the release as a whole.
    public var change: String?
    public var reason: String
    public var at: Date
    public var session: String?
    public var cleared: ReleaseCleared?
    /// The stopped release it came from (crow#2019).
    public var from: String?
    /// The release it moved to when this one was stopped (crow#2019).
    public var movedTo: String?

    enum CodingKeys: String, CodingKey { case id, change, reason, at, session, cleared, from, movedTo = "moved_to" }

    public init(id: String, change: String?, reason: String, at: Date, session: String?) {
        self.id = id
        self.change = change
        self.reason = reason
        self.at = at
        self.session = session
    }
}

/// A question that blocks the release until it is answered.
public struct ReleaseQuestion: Codable, Equatable, Sendable {
    /// `q1`, `q2`, … in this release.
    public var id: String
    public var change: String?
    public var question: String
    public var at: Date
    public var session: String?
    public var cleared: ReleaseCleared?
    /// As ``ReleaseHold/from`` and ``ReleaseHold/movedTo``.
    public var from: String?
    public var movedTo: String?

    enum CodingKeys: String, CodingKey { case id, change, question, at, session, cleared, from, movedTo = "moved_to" }

    public init(id: String, change: String?, question: String, at: Date, session: String?) {
        self.id = id
        self.change = change
        self.question = question
        self.at = at
        self.session = session
    }
}

/// One approval by the operator: who, when, and for exactly what (crow#2018).
/// It is given once, on the release's card, and never edited: a new one gets a
/// new id.
public struct ReleaseApproval: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// The repo's recipe, at one version. It holds for its later releases.
        case recipe
        /// The read-only checks and tests in `items`.
        case reads
        /// Pushing this tag at this commit, once.
        case tag
        /// The tests in `items` that write, spend or reach people.
        case tests
        /// Filing the findings in `items`.
        case filing
        /// Running the failed jobs of its run again, once (crow#2019).
        case rerun
        /// Cancelling its run before the deploy job starts (crow#2019).
        case cancelRun = "cancel_run"
        /// Running the commands in `items`, once: they roll it back (crow#2019).
        case rollback
    }

    /// `reads-1`, `tag-2`, …; `recipe-3` for version 3 of the recipe.
    public var id: String
    public var kind: String
    public var by: String
    public var at: Date
    /// What was on the card when they approved. An approval covers this commit
    /// only: one that names another commit covers nothing here.
    public var commit: String
    public var recipeVersion: Int?
    /// The checks or tests it covers, word for word.
    public var items: [String]
    /// Everything the card showed then.
    public var shown: ReleaseShown?
    /// The tests that ran and the findings that were filed under it, of
    /// `items`. It covers each of them once.
    public var used: [String]?
    /// Set when it stopped counting before it was used up: the operator
    /// cancelled or stopped, or something it was given for changed.
    public var ended: ReleaseEnded?

    public init(
        id: String, kind: Kind, by: String, at: Date, commit: String, recipeVersion: Int?, items: [String] = [],
        shown: ReleaseShown? = nil
    ) {
        self.id = id
        self.kind = kind.rawValue
        self.by = by
        self.at = at
        self.commit = commit
        self.recipeVersion = recipeVersion
        self.items = items
        self.shown = shown
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, by, at, commit, recipeVersion = "recipe_version", items, shown, used, ended
    }
}

/// What a card showed when the operator pressed a button on it (crow#2018).
/// The page sends it back with the approval, and `crowd` refuses one that is
/// no longer how things are.
public struct ReleaseShown: Codable, Equatable, Sendable {
    public var commit: String
    /// `#12 Title`, in the order they merged.
    public var changes: [String]
    public var risks: [String]
    /// The checks and baselines, with how each went.
    public var checks: [String]
    /// The repo's newest recipe; nil when it has none.
    public var recipeVersion: Int?
    /// What this one approval covers.
    public var items: [String]

    public init(
        commit: String, changes: [String], risks: [String], checks: [String], recipeVersion: Int?, items: [String]
    ) {
        self.commit = commit
        self.changes = changes
        self.risks = risks
        self.checks = checks
        self.recipeVersion = recipeVersion
        self.items = items
    }

    enum CodingKeys: String, CodingKey {
        case commit, changes, risks, checks, recipeVersion = "recipe_version", items
    }
}

/// When and why an approval stopped counting.
public struct ReleaseEnded: Codable, Equatable, Sendable {
    public var at: Date
    /// The operator who ended it; nil when Crow did.
    public var by: String?
    public var why: String

    public init(at: Date, by: String?, why: String) {
        self.at = at
        self.by = by
        self.why = why
    }
}

/// The operator stopped a release before its tag.
public struct ReleaseStop: Codable, Equatable, Sendable {
    public var at: Date
    public var by: String
    /// The next plan, which its changes and holds moved to (crow#2019).
    public var movedTo: String?

    public init(at: Date, by: String) {
        self.at = at
        self.by = by
    }

    enum CodingKeys: String, CodingKey { case at, by, movedTo = "moved_to" }
}

/// A line for the release's session. It is kept until the session took it, so
/// a restart loses none.
public struct ReleaseMessage: Codable, Equatable, Sendable {
    /// The id it goes under, so a runner that took it once applies it once.
    public var id: UUID
    public var text: String
    public var at: Date
    /// Someone has to act on it: when the session is gone, the primary Manager
    /// is told (crow#2021).
    public var must: Bool?

    public init(id: UUID = UUID(), text: String, at: Date, must: Bool? = nil) {
        self.id = id
        self.text = text
        self.at = at
        self.must = must
    }
}

/// One thing Crow did for the release, written before it starts and again
/// when it ends (crow#2018), so a restart never does it twice.
public struct ReleaseAction: Codable, Equatable, Sendable {
    /// How pushing the tag ended.
    public enum TagOutcome: String, Sendable, CaseIterable {
        /// The tag is on GitHub at the approved commit, and this push put it there.
        case pushed
        /// It was there at the approved commit already: someone else tagged it.
        case outside
        /// It is on GitHub at another commit.
        case elsewhere
        /// It isn't on GitHub. The operator can approve again.
        case notPushed = "not_pushed"
    }

    /// How asking GitHub to run the failed jobs again ended (crow#2019).
    public enum RerunOutcome: String, Sendable, CaseIterable {
        case started
        /// Someone had run it again already.
        case outside
        /// Nothing was run again. The operator can approve again.
        case notDone = "not_done"
    }

    /// How cancelling the run ended (crow#2019).
    public enum CancelOutcome: String, Sendable, CaseIterable {
        /// GitHub took the request, or gave no clear answer. The run says how
        /// it ends.
        case asked
        /// The run ended before its deploy job started.
        case stopped
        /// The run stopped, and how far it got isn't known: a repo with no
        /// deploy job may have published some of it.
        case partway
        case tooLate = "too_late"
        case notDone = "not_done"
        /// Another run took its place before Crow saw how it ended.
        case lost
    }

    /// What the session said of the roll-back it ran (crow#2019).
    public enum RollbackOutcome: String, Sendable, CaseIterable {
        case done, failed
        /// Its commands were changed or removed after the operator approved
        /// them, before the session said how it went. Some may have run.
        case unreported
    }

    public static let tag = "tag"
    public static let rerun = "rerun"
    public static let cancelRun = "cancel_run"
    public static let rollback = "rollback"

    public var id: String
    /// `tag`, `rerun`, `cancel_run` or `rollback`.
    public var kind: String
    /// The ``ReleaseApproval/id`` that allowed it.
    public var approval: String?
    public var startedAt: Date
    public var finishedAt: Date?
    /// How it ended; nil while it isn't known.
    public var outcome: String?
    public var detail: String?
    /// The run it was about, and the attempt that had failed, was cancelled or
    /// was rolled back (crow#2019).
    public var run: Int?
    public var attempt: Int?
    /// A roll-back that was reported while that attempt still deployed. The
    /// deploy may have finished over it, so it says nothing about production.
    public var duringDeploy: Bool?
    /// When a read of GitHub, long enough after a tag or a run again, didn't
    /// show it. Nil: it showed, or GitHub wasn't read since.
    public var unseenAt: Date?

    public init(id: String, kind: String, approval: String?, startedAt: Date) {
        self.id = id
        self.kind = kind
        self.approval = approval
        self.startedAt = startedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, approval, startedAt = "started_at", finishedAt = "finished_at", outcome, detail
        case run, attempt, duringDeploy = "during_deploy", unseenAt = "unseen_at"
    }
}

/// The workflow run the tag started, as it was last seen (#2016).
public struct ReleaseRun: Codable, Equatable, Sendable {
    public var id: Int
    public var url: String
    public var workflow: String?
    /// Goes up when someone re-runs it.
    public var attempt: Int?
    public var startedAt: Date?
    public var status: String
    public var conclusion: String?
    /// The longest of the workflow's last runs, in seconds; 0 when it has none.
    public var longestRecent: Int?
    /// The recipe's deploy job, read apart from the run: a run can end red
    /// although its deploy passed.
    public var deployStatus: String?
    public var deployConclusion: String?
    /// When it was first read as it is here.
    public var readAt: Date

    public init(id: Int, url: String, status: String, readAt: Date) {
        self.id = id
        self.url = url
        self.status = status
        self.readAt = readAt
    }

    enum CodingKeys: String, CodingKey {
        case id, url, workflow, attempt, startedAt = "started_at", status, conclusion
        case longestRecent = "longest_recent_seconds", deployStatus = "deploy_status"
        case deployConclusion = "deploy_conclusion", readAt = "read_at"
    }
}

/// When this version was seen live, and what showed it (#2016).
public struct ReleaseLive: Codable, Equatable, Sendable {
    public var at: Date
    public var evidence: String
    /// The recipe whose checks showed it. It counts only while the repo's
    /// recipe still tells what is live in the same way.
    public var recipeVersion: Int?

    public init(at: Date, evidence: String, recipeVersion: Int? = nil) {
        self.at = at
        self.evidence = evidence
        self.recipeVersion = recipeVersion
    }

    enum CodingKeys: String, CodingKey { case at, evidence, recipeVersion = "recipe_version" }
}

/// Something the session found out about a release before its tag (crow#2017),
/// for its card: a risky change, a check or a baseline. Crow keeps it and works
/// none of it out.
public struct ReleaseNote: Codable, Equatable, Sendable {
    /// A new case must raise ``ReleaseRecord/currentSchema``.
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// `name` is the ``ReleaseChange/id``, `note` is why.
        case risk
        /// `result` is `passed` or `failed`.
        case check
        /// What production does before the deploy. `result` is `taken` or
        /// `missing`.
        case baseline

        public var results: [String] {
            switch self {
            case .risk: []
            case .check: ["passed", "failed"]
            case .baseline: ["taken", "missing"]
            }
        }
    }

    public var kind: Kind
    public var name: String
    public var result: String?
    public var note: String?
    public var at: Date
    public var session: String?
    /// The commit the release was pinned to then. A check of another commit
    /// says nothing about this one.
    public var commit: String

    public init(
        kind: Kind, name: String, result: String?, note: String?, at: Date, session: String?, commit: String
    ) {
        self.kind = kind
        self.name = name
        self.result = result
        self.note = note
        self.at = at
        self.session = session
        self.commit = commit
    }
}

/// One test of the released version, as `crow release note --kind test` keeps it.
public struct ReleaseTest: Codable, Equatable, Sendable {
    /// What a test does besides reading. A new case must raise
    /// ``ReleaseRecord/currentSchema``.
    public enum Effect: String, Codable, Sendable, CaseIterable {
        case writes, spends
        case reachesPeople = "reaches_people"
    }

    public var id: String
    public var title: String
    /// `passed`, `failed` or `skipped`; nil until it ran.
    public var result: String?
    public var at: Date?
    public var note: String?
    /// Empty: it only reads. Nil: nobody said (crow#2018).
    public var effects: [Effect]?
    /// What it does, in words: what the operator approves.
    public var does: String?
    /// The approval it ran under.
    public var approval: String?
    /// True when it ran while approvals were on and none named it.
    public var unapproved: Bool?
    /// The release that handed it on, open (crow#2019).
    public var from: String?
    /// The release it moved to. It isn't open here any more.
    public var movedTo: String?

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }

    /// It still has to run, here.
    public var isOpen: Bool { result == nil && movedTo == nil }

    enum CodingKeys: String, CodingKey {
        case id, title, result, at, note, effects, does, approval, unapproved, from, movedTo = "moved_to"
    }
}

/// Something the tests turned up, filed as an issue only once the operator
/// approved it (crow#2018).
public struct ReleaseFinding: Codable, Equatable, Sendable {
    /// `f1`, `f2`, … in this release.
    public var id: String
    public var title: String
    /// What was seen, and where it would be filed.
    public var note: String?
    public var at: Date
    public var session: String?
    /// When it was filed; nil until then.
    public var filedAt: Date?
    /// The approval it was filed under.
    public var approval: String?
    /// True when it was filed while approvals were on and none named it.
    public var unapproved: Bool?

    public init(id: String, title: String, note: String?, at: Date, session: String?) {
        self.id = id
        self.title = title
        self.note = note
        self.at = at
        self.session = session
    }

    enum CodingKeys: String, CodingKey {
        case id, title, note, at, session, filedAt = "filed_at", approval, unapproved
    }
}
