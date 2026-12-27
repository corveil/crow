import Foundation

/// One release: one repo, one version, one commit (crow#2015, ADR 0046).
///
/// `crowd` keeps it in Application Support (`ReleaseStore`). `crow release`
/// writes the plan, the holds, the questions and the order. `ReleaseWatcher`
/// writes `watch`, `run` and `live` (crow#2016). The approvals and actions
/// have their place here, and stay empty until the ticket that fills them
/// (#2018).
///
/// A field added later must be optional, or raise ``currentSchema``: an older
/// `crowd` refuses a newer schema and leaves the file alone.
public struct ReleaseRecord: Codable, Equatable, Sendable {
    public static let currentSchema = 1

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

    /// The Crow session that works on it.
    public var session: String?
    /// The release's page on claude.ai.
    public var page: String?

    public init(
        id: ReleaseID, commit: String, createdAt: Date, since: String, sinceCommit: String, sinceChosen: Bool = false,
        changes: [ReleaseChange], recipeVersion: Int? = nil, session: String? = nil, page: String? = nil
    ) {
        schema = Self.currentSchema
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
    public var openHolds: [ReleaseHold] { holds.filter { $0.cleared == nil } }
    public var openQuestions: [ReleaseQuestion] { questions.filter { $0.cleared == nil } }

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
        case recipeVersion = "recipe_version", approvals, actions, run, live, watch, reads, notes, tests, session, page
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

    public init(id: String, change: String?, question: String, at: Date, session: String?) {
        self.id = id
        self.change = change
        self.question = question
        self.at = at
        self.session = session
    }
}

/// One approval by the operator: who, when, and for exactly what (#2018).
public struct ReleaseApproval: Codable, Equatable, Sendable {
    public var id: String
    /// What it allows: `reads`, `tag`, …
    public var kind: String
    public var by: String
    public var at: Date
    /// What was on the card when they approved. An approval covers this commit
    /// and recipe only: one that names another commit covers nothing here.
    public var commit: String
    public var recipeVersion: Int?
    /// The checks or commands it covers, word for word.
    public var items: [String]

    public init(
        id: String, kind: String, by: String, at: Date, commit: String, recipeVersion: Int?, items: [String] = []
    ) {
        self.id = id
        self.kind = kind
        self.by = by
        self.at = at
        self.commit = commit
        self.recipeVersion = recipeVersion
        self.items = items
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, by, at, commit, recipeVersion = "recipe_version", items
    }
}

/// One thing Crow did for the release, written before it starts and again
/// when it ends (#2018), so a restart never does it twice.
public struct ReleaseAction: Codable, Equatable, Sendable {
    public var id: String
    /// `tag`, `rerun`, `cancel`, …
    public var kind: String
    /// The ``ReleaseApproval/id`` that allowed it.
    public var approval: String?
    public var startedAt: Date
    public var finishedAt: Date?
    /// How it ended; nil while it isn't known.
    public var outcome: String?
    public var detail: String?

    public init(id: String, kind: String, approval: String?, startedAt: Date) {
        self.id = id
        self.kind = kind
        self.approval = approval
        self.startedAt = startedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, approval, startedAt = "started_at", finishedAt = "finished_at", outcome, detail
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
    public var id: String
    public var title: String
    /// `passed`, `failed` or `skipped`; nil until it ran.
    public var result: String?
    public var at: Date?
    public var note: String?

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}
