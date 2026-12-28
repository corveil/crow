import CrowCore
import CrowProvider
import Foundation

// The CI queue controller's policy (crow#1787), ported from the
// retired `crow-ci-queue` skill (CROW-1365, crow#1983). Pure: GitHub JSON in,
// decisions out. `CIQueueController` does the reads and writes.
//
// The policy is the skill's:
// - One holder per repo carries `ci:full`; every other queued PR is stripped.
// - Queued = open PRs of live work sessions, on the session's own branch,
//   carrying `crow:merge`, in repos that follow the CI Gate convention.
//   Anything else is reported, never touched.
// - Order: the operator's order first, then oldest first. Ready = open, not a
//   draft, approved, not conflicting, not held.
// - Only suites created at or after the latest `ci:full` label event count; a
//   lone `CI Gate` red with every job skipped is "the suite didn't run".

// MARK: - Facts

/// The labeled suite's state, for a PR that carries `ci:full`.
public enum CIQueueRunState: String, Sendable, Equatable {
    /// Labeled, but no suite of the gated workflow has reported since.
    case pending
    case running
    case success
    /// A job other than `CI Gate` ended red: a real failure.
    case failure
    /// Only `CI Gate` red, every job skipped: the suite didn't run on this
    /// head (a push raced the label).
    case skipped
}

public struct CIQueueRun: Sendable, Equatable {
    public var state: CIQueueRunState
    public var url: String?
    public var workflow: String?
    public var createdAt: Date?
    public var completedAt: Date?
    public var failedChecks: [String]

    public init(
        state: CIQueueRunState, url: String? = nil, workflow: String? = nil,
        createdAt: Date? = nil, completedAt: Date? = nil, failedChecks: [String] = []
    ) {
        self.state = state
        self.url = url
        self.workflow = workflow
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.failedChecks = failedChecks
    }
}

/// One PR as the queue and the merge train read it.
public struct CIQueuePR: Sendable, Equatable {
    public var number: Int
    public var url: String
    public var title: String
    /// `OPEN`, `MERGED` or `CLOSED`.
    public var state: String
    public var draft: Bool
    public var createdAt: Date?
    public var mergedAt: Date?
    public var author: String?
    public var base: String
    /// The head commit.
    public var head: String
    public var headRef: String
    public var review: String?
    public var mergeable: String?
    public var mergeState: String?
    /// Whether GitHub auto-merge is armed on it.
    public var autoMergeArmed: Bool
    public var labels: [String]
    /// The latest `ci:full` labeled / unlabeled timeline events.
    public var labeledAt: Date?
    public var labeledBy: String?
    public var unlabeledAt: Date?
    public var unlabeledBy: String?
    /// A `CI Gate` check on the head: the convention, without a repo name.
    public var hasGate: Bool
    /// Suites on the head that belong to a workflow run.
    public var headRuns: Int
    public var headWorkflows: [String]
    /// The workflows whose suite on this head has a `CI Gate` check.
    public var gatedWorkflows: [String]
    /// The labeled suite; nil when the PR doesn't carry `ci:full`.
    public var run: CIQueueRun?

    // What the merge gate's merge-without-review path reads (crow#1817),
    // with the same meanings as on `PRRecord`. Only that path reads them.
    /// `statusCheckRollup.state`, or "" when no check ever reported.
    public var checksState: String
    public var latestReviewStates: [String]
    /// The commit each latest APPROVED review was given on (crow#1817).
    public var approvedCommitOids: [String]
    public var changesRequestedReviewerLogins: [String]
    public var pendingReviewerLogins: [String]
    public var hasPendingReviewRequest: Bool
    public var reviewsFetched: Bool
    public var selfReviewState: SelfReviewState
    /// The review rule the queue applies to this PR: `reviewDecision ==
    /// APPROVED` until the controller sets the repo's own rule, from its
    /// merge-without-review and self-review lists (crow#1817, crow#1909).
    /// Policy, not a fact read from GitHub.
    public var gate: MergeGateRules = .approvedOnly
    /// The operator pressed Merge PR for it, where the merge train acts
    /// (crow#1983). Not read from GitHub either.
    public var mergeAsked = false

    public init(
        number: Int, url: String = "", title: String = "", state: String = "OPEN",
        draft: Bool = false, createdAt: Date? = nil, mergedAt: Date? = nil, author: String? = nil,
        base: String = "main", head: String = "", headRef: String = "", review: String? = "APPROVED",
        mergeable: String? = "MERGEABLE", mergeState: String? = "CLEAN", autoMergeArmed: Bool = false,
        labels: [String] = [], labeledAt: Date? = nil, labeledBy: String? = nil,
        unlabeledAt: Date? = nil, unlabeledBy: String? = nil, hasGate: Bool = false,
        headRuns: Int = 0, headWorkflows: [String] = [], gatedWorkflows: [String] = [],
        run: CIQueueRun? = nil, checksState: String = "", latestReviewStates: [String] = [],
        approvedCommitOids: [String] = [], changesRequestedReviewerLogins: [String] = [], pendingReviewerLogins: [String] = [],
        hasPendingReviewRequest: Bool = false, reviewsFetched: Bool = false,
        selfReviewState: SelfReviewState = .missing, gate: MergeGateRules = .approvedOnly
    ) {
        self.number = number
        self.url = url
        self.title = title
        self.state = state
        self.draft = draft
        self.createdAt = createdAt
        self.mergedAt = mergedAt
        self.author = author
        self.base = base
        self.head = head
        self.headRef = headRef
        self.review = review
        self.mergeable = mergeable
        self.mergeState = mergeState
        self.autoMergeArmed = autoMergeArmed
        self.labels = labels
        self.labeledAt = labeledAt
        self.labeledBy = labeledBy
        self.unlabeledAt = unlabeledAt
        self.unlabeledBy = unlabeledBy
        self.hasGate = hasGate
        self.headRuns = headRuns
        self.headWorkflows = headWorkflows
        self.gatedWorkflows = gatedWorkflows
        self.run = run
        self.checksState = checksState
        self.latestReviewStates = latestReviewStates
        self.approvedCommitOids = approvedCommitOids
        self.changesRequestedReviewerLogins = changesRequestedReviewerLogins
        self.pendingReviewerLogins = pendingReviewerLogins
        self.hasPendingReviewRequest = hasPendingReviewRequest
        self.reviewsFetched = reviewsFetched
        self.selfReviewState = selfReviewState
        self.gate = gate
    }

    public var isOpen: Bool { state == "OPEN" }

    /// The `ci:full` label as the PR carries it (any case), or nil.
    public var fullLabelName: String? {
        labels.first { $0.caseInsensitiveCompare(CIGateConvention.fullSuiteLabel) == .orderedSame }
    }

    public var fullLabel: Bool { fullLabelName != nil }

    /// Set to Ship as far as the queue can tell: it carries `crow:merge`, or
    /// crowd left the label off because of `ci:full`.
    public var mergeLabel: Bool {
        gate.shipsUnlabeled
            || labels.contains { $0.caseInsensitiveCompare(AutoMergeController.autoMergeLabel) == .orderedSame }
    }

    /// Whether the label read is backed by the PR's own label events: the
    /// latest `ci:full` event is a `labeled`, or there is no `unlabeled` one
    /// at all. A list read seconds after a strip can still show the label
    /// (crow#1787 saw two such stale contentions in one night), so the queue
    /// strips another PR only when this holds.
    public var labelConfirmed: Bool {
        guard fullLabel else { return false }
        guard let off = unlabeledAt else { return true }
        guard let on = labeledAt else { return false }
        return on >= off
    }

    /// Why it isn't ready, before the operator's hold.
    public var reasons: [String] {
        var out: [String] = []
        if !isOpen { out.append(state.lowercased()) }
        if draft { out.append("draft") }
        out += reviewReasons
        if !mergeLabel { out.append(CIQueuePolicy.noMergeLabelReason) }
        if mergeable == "CONFLICTING" { out.append("merge conflict") }
        return out
    }

    /// The merge gate's review half under ``gate`` (crow#1817), in the
    /// queue's words. Empty when the review passes.
    public var reviewReasons: [String] {
        let facts = gateFacts
        let reasons = MergeGate.reviewReasons(facts, rules: gate)
        guard !reasons.isEmpty else { return [] }
        // A plain refusal keeps the words the queue always used.
        if reasons == [.changesRequested] || reasons == [.notApproved] {
            switch review {
            case "CHANGES_REQUESTED": return ["changes requested"]
            case "REVIEW_REQUIRED": return ["not approved yet"]
            default:
                return reasons == [.changesRequested]
                    ? ["changes requested"] : ["review decision is \(review ?? "none")"]
            }
        }
        return reasons.map { $0.sentence(facts) }
    }

    /// This PR as the merge gate reads it.
    public var gateFacts: MergeGateFacts {
        MergeGateFacts(
            number: number, state: state, isDraft: draft, mergeable: mergeable ?? "UNKNOWN",
            mergeStateStatus: mergeState ?? "UNKNOWN", checksState: checksState, reviewDecision: review ?? "",
            latestReviewStates: latestReviewStates, headRefOid: head, approvedCommitOids: approvedCommitOids,
            reviewsFetched: reviewsFetched,
            changesRequestedReviewerLogins: changesRequestedReviewerLogins,
            pendingReviewerLogins: pendingReviewerLogins, hasPendingReviewRequest: hasPendingReviewRequest,
            selfReviewState: selfReviewState, labels: labels)
    }

    public var ready: Bool { reasons.isEmpty }

    /// Convention evidence on this PR: a `CI Gate` check, `ci:full` now, or a
    /// `ci:full` label event in its timeline (a head pushed seconds ago has no
    /// checks yet, CROW-1374).
    public var showsConvention: Bool {
        hasGate || fullLabel || labeledAt != nil || unlabeledAt != nil
    }
}

// MARK: - GitHub reads

public enum CIQueueGitHubParse {
    /// One PR, its `ci:full` label events and its head's check suites. `lbl:`
    /// aliases `label`. `autoMergeRequest` is there so that "green but not
    /// merging" names the reason.
    public static let prQuery = """
    query($owner: String!, $name: String!, $number: Int!) {
      repository(owner: $owner, name: $name) {
        pullRequest(number: $number) {
          number url title state isDraft createdAt mergedAt
          author { login }
          baseRefName headRefName headRefOid reviewDecision mergeable mergeStateStatus
          autoMergeRequest { enabledAt }
          labels(first: 50) { nodes { name } }
          latestReviews(first: 20) { nodes { author { login } state commit { oid } } }
          reviewRequests(first: 20) {
            totalCount
            nodes { requestedReviewer { __typename ... on User { login } } }
          }
          timelineItems(last: 50, itemTypes: [LABELED_EVENT, UNLABELED_EVENT]) {
            nodes {
              __typename
              ... on LabeledEvent { createdAt actor { login } lbl: label { name } }
              ... on UnlabeledEvent { createdAt actor { login } lbl: label { name } }
            }
          }
          commits(last: 1) { nodes { commit {
            statusCheckRollup { state contexts(first: 100) { nodes {
              ... on CheckRun { name status conclusion startedAt completedAt checkSuite { workflowRun { workflow { name } } } }
              ... on StatusContext { context state createdAt }
            } } }
            checkSuites(last: 50) { nodes {
              status conclusion createdAt updatedAt
              workflowRun { url workflow { name } }
              checkRuns(first: 50) { nodes { name status conclusion } }
            } }
          } } }
        }
      }
    }
    """

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case malformed(String)
        public var description: String {
            switch self { case .malformed(let why): return why }
        }
    }

    /// The GraphQL response for ``prQuery`` → facts.
    public static func parsePR(_ text: String) throws -> CIQueuePR {
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParseError.malformed("not JSON: \(text.prefix(200))")
        }
        guard let p = ((root["data"] as? [String: Any])?["repository"] as? [String: Any])?["pullRequest"]
                as? [String: Any],
              let number = p["number"] as? Int else {
            let errors = (root["errors"] as? [[String: Any]])?.compactMap { $0["message"] as? String }
            throw ParseError.malformed(errors?.joined(separator: "; ") ?? "no pullRequest in the response")
        }
        let labels = nodes(p["labels"]).compactMap { $0["name"] as? String }
        let isFull: ([String: Any]) -> Bool = {
            (($0["lbl"] as? [String: Any])?["name"] as? String)?
                .caseInsensitiveCompare(CIGateConvention.fullSuiteLabel) == .orderedSame
        }
        let events = nodes(p["timelineItems"])
        let on = events.last { $0["__typename"] as? String == "LabeledEvent" && isFull($0) }
        let off = events.last { $0["__typename"] as? String == "UnlabeledEvent" && isFull($0) }
        let commit = (nodes(p["commits"]).first?["commit"] as? [String: Any]) ?? [:]
        let rollup = commit["statusCheckRollup"] as? [String: Any]
        let contexts = nodes(rollup?["contexts"])
        let suites = nodes(commit["checkSuites"]).filter { $0["workflowRun"] is [String: Any] }

        func workflow(_ suite: [String: Any]) -> String? {
            ((suite["workflowRun"] as? [String: Any])?["workflow"] as? [String: Any])?["name"] as? String
        }
        func runs(_ suite: [String: Any]) -> [[String: Any]] { nodes(suite["checkRuns"]) }
        let gated = Array(Set(suites.filter {
            runs($0).contains { $0["name"] as? String == CIGateConvention.checkName }
        }.compactMap(workflow))).sorted()
        let hasGate = contexts.contains {
            (($0["name"] as? String) ?? ($0["context"] as? String)) == CIGateConvention.checkName
        } || !gated.isEmpty

        let labeledAt = date(on?["createdAt"])
        let fullLabel = labels.contains {
            $0.caseInsensitiveCompare(CIGateConvention.fullSuiteLabel) == .orderedSame
        }
        var run: CIQueueRun?
        if fullLabel {
            run = CIQueueRun(state: .pending)
            if let labeledAt {
                let after = suites.filter { suite in
                    guard let created = date(suite["createdAt"]), created >= labeledAt,
                          let name = workflow(suite) else { return false }
                    return gated.contains(name)
                }.sorted { (date($0["createdAt"]) ?? .distantPast) < (date($1["createdAt"]) ?? .distantPast) }
                if let s = after.last {
                    let completed = s["status"] as? String == "COMPLETED"
                    let bad = runs(s).filter {
                        $0["name"] as? String != CIGateConvention.checkName
                            && CIGateConvention.terminalNonSuccessConclusions.contains(($0["conclusion"] as? String) ?? "")
                    }.compactMap { $0["name"] as? String }
                    let state: CIQueueRunState =
                        !completed ? .running
                        : s["conclusion"] as? String == "SUCCESS" ? .success
                        : !bad.isEmpty ? .failure : .skipped
                    run = CIQueueRun(
                        state: state,
                        url: (s["workflowRun"] as? [String: Any])?["url"] as? String,
                        workflow: workflow(s),
                        createdAt: date(s["createdAt"]),
                        completedAt: completed ? date(s["updatedAt"]) : nil,
                        failedChecks: bad)
                }
            }
        }

        // Who still requests changes (crow#1817), deduped in order, as the
        // board poll reads it.
        var seenLogins = Set<String>()
        let changesRequestedLogins = nodes(p["latestReviews"])
            .filter { $0["state"] as? String == "CHANGES_REQUESTED" }
            .compactMap { ($0["author"] as? [String: Any])?["login"] as? String }
            .filter { !$0.isEmpty && seenLogins.insert($0).inserted }

        return CIQueuePR(
            number: number,
            url: p["url"] as? String ?? "",
            title: p["title"] as? String ?? "",
            state: p["state"] as? String ?? "OPEN",
            draft: p["isDraft"] as? Bool ?? false,
            createdAt: date(p["createdAt"]),
            mergedAt: date(p["mergedAt"]),
            author: (p["author"] as? [String: Any])?["login"] as? String,
            base: p["baseRefName"] as? String ?? "",
            head: p["headRefOid"] as? String ?? "",
            headRef: p["headRefName"] as? String ?? "",
            review: p["reviewDecision"] as? String,
            mergeable: p["mergeable"] as? String,
            mergeState: p["mergeStateStatus"] as? String,
            autoMergeArmed: p["autoMergeRequest"] is [String: Any],
            labels: labels,
            labeledAt: labeledAt,
            labeledBy: (on?["actor"] as? [String: Any])?["login"] as? String,
            unlabeledAt: date(off?["createdAt"]),
            unlabeledBy: (off?["actor"] as? [String: Any])?["login"] as? String,
            hasGate: hasGate,
            headRuns: suites.count,
            headWorkflows: Array(Set(suites.compactMap(workflow))).sorted(),
            gatedWorkflows: gated,
            run: run,
            // The latest run of each check: the reds from before `ci:full` keep
            // GitHub's own rollup at FAILURE after the suite passed.
            checksState: GitHubCodeBackend.effectiveChecksState(rollup: rollup),
            latestReviewStates: nodes(p["latestReviews"]).compactMap { $0["state"] as? String },
            approvedCommitOids: GitHubCodeBackend.approvedCommitOids(nodes(p["latestReviews"])),
            changesRequestedReviewerLogins: changesRequestedLogins,
            pendingReviewerLogins: nodes(p["reviewRequests"])
                .compactMap { ($0["requestedReviewer"] as? [String: Any])?["login"] as? String }
                .filter { !$0.isEmpty },
            hasPendingReviewRequest: (((p["reviewRequests"] as? [String: Any])?["totalCount"] as? Int) ?? 0) > 0,
            reviewsFetched: p["latestReviews"] is [String: Any] && p["reviewRequests"] is [String: Any],
            selfReviewState: SelfReviewState.from(statusState: contexts.last {
                $0["context"] as? String == ReviewBodyPost.selfReviewContext
            }?["state"] as? String))
    }

    /// `gh pr list --label ci:full --json number,title,url,author,headRefName`
    /// → the open PRs carrying `ci:full`, for reporting the ones outside the
    /// queue. Nil when the output isn't that list.
    public static func parseLabeledList(_ text: String) -> [CIQueueForeignPR]? {
        guard let data = text.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        return arr.compactMap { row in
            guard let number = row["number"] as? Int else { return nil }
            return CIQueueForeignPR(
                number: number,
                title: row["title"] as? String ?? "",
                url: row["url"] as? String ?? "",
                author: (row["author"] as? [String: Any])?["login"] as? String)
        }
    }

    /// `gh api repos/{repo}/compare/{base}...{sha}` → `behind_by`.
    public static func parseBehindBy(_ text: String) -> Int? {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["behind_by"] as? Int
    }

    static func nodes(_ any: Any?) -> [[String: Any]] {
        ((any as? [String: Any])?["nodes"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    }

    static func date(_ any: Any?) -> Date? {
        guard let s = any as? String else { return nil }
        // A formatter per call: `ISO8601DateFormatter` isn't Sendable, and these
        // run a few dozen times a minute at most.
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }
}

/// An open PR carrying `ci:full` that the queue doesn't own (Dependabot, a
/// teammate). Reported, never touched.
public struct CIQueueForeignPR: Sendable, Equatable {
    public var number: Int
    public var title: String
    public var url: String
    public var author: String?

    public init(number: Int, title: String = "", url: String = "", author: String? = nil) {
        self.number = number
        self.title = title
        self.url = url
        self.author = author
    }
}

// MARK: - The queue

/// The live work session a PR belongs to.
public struct CIQueueSessionRef: Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var status: String
    /// The session's branch; nil when unknown (no worktree recorded).
    public var branch: String?
    /// Its PR's merge setting (crow#1977).
    public var mergeSetting: SessionAutonomy?

    public init(id: UUID, name: String, status: String, branch: String?, mergeSetting: SessionAutonomy? = nil) {
        self.id = id
        self.name = name
        self.status = status
        self.branch = branch
        self.mergeSetting = mergeSetting
    }
}

/// A PR link one live session holds, before GitHub is read.
public struct CIQueueTracked: Sendable, Equatable {
    public var repo: String
    public var number: Int
    public var url: String
    public var session: CIQueueSessionRef

    public init(repo: String, number: Int, url: String, session: CIQueueSessionRef) {
        self.repo = repo
        self.number = number
        self.url = url
        self.session = session
    }

    /// `https://github.com/{owner}/{name}/pull/{n}` → (lowercased repo, n).
    /// Nil unless the repo is a plain `owner/name` slug: a session's PR link
    /// is the operator's text, and the repo goes to `gh` (`-F owner=@…` would
    /// read a file).
    public static func parse(url: String) -> (repo: String, number: Int)? {
        let prefix = "https://github.com/"
        guard url.lowercased().hasPrefix(prefix) else { return nil }
        let parts = url.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[2] == "pull", !parts[0].isEmpty, !parts[1].isEmpty,
              let number = Int(parts[3].prefix { $0.isNumber }), number > 0 else { return nil }
        let repo = "\(parts[0])/\(parts[1])".lowercased()
        guard CIQueueControlsStore.isRepoSlug(repo) else { return nil }
        return (repo, number)
    }
}

/// A tracked PR with what GitHub said about it.
public struct CIQueueEntry: Sendable, Equatable {
    public var tracked: CIQueueTracked
    /// Nil when the read failed.
    public var facts: CIQueuePR?
    public var error: String?

    public init(tracked: CIQueueTracked, facts: CIQueuePR?, error: String? = nil) {
        self.tracked = tracked
        self.facts = facts
        self.error = error
    }

    /// The PR belongs to its session: its head branch is the session's
    /// branch. Unknown on either side counts as its own: an
    /// unreadable PR must still block writes.
    public var own: Bool {
        guard let facts, let branch = tracked.session.branch else { return true }
        return facts.headRef == branch
    }
}

/// One PR in a repo's queue, with the operator's controls applied.
public struct CIQueueItem: Sendable, Equatable {
    public var pr: CIQueuePR
    public var session: CIQueueSessionRef
    public var held: Bool

    public var reasons: [String] { pr.reasons + (held ? ["held by the operator"] : []) }
    public var ready: Bool { reasons.isEmpty }
    public var number: Int { pr.number }
}

/// The operator's per-repo controls (the queue file).
public struct CIQueueControls: Sendable, Equatable, Codable {
    public var repo: String
    /// The skill's "queue this PR with no session". The controller doesn't
    /// take it (only session PRs are queued); kept so a write preserves it.
    public var add: [Int]
    /// These go first, in this order.
    public var order: [Int]
    /// Never labeled; stripped if they carry `ci:full`.
    public var hold: [Int]
    /// "Let it run": never stripped, never labeled, never the holder — the
    /// rule for a PR the operator labeled by hand (crow#1787).
    public var run: [Int]
    /// Session PRs the operator chose to merge by hand before a PR had a merge
    /// setting: never asked about. Read, not written, since crow#1977: that
    /// choice is Hold now.
    public var manual: [Int]
    /// No queue writes in this repo.
    public var stopped: Bool
    /// The PR the controller last labeled or kept. Controller state, so a
    /// restart can still tell "someone removed ci:full from the holder" from
    /// "nothing is running".
    public var holder: Int?

    public init(
        repo: String, add: [Int] = [], order: [Int] = [], hold: [Int] = [], run: [Int] = [],
        manual: [Int] = [], stopped: Bool = false, holder: Int? = nil
    ) {
        self.repo = repo
        self.add = add
        self.order = order
        self.hold = hold
        self.run = run
        self.manual = manual
        self.stopped = stopped
        self.holder = holder
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        repo = try c.decode(String.self, forKey: .repo).lowercased()
        add = try c.decodeIfPresent([Int].self, forKey: .add) ?? []
        order = try c.decodeIfPresent([Int].self, forKey: .order) ?? []
        hold = try c.decodeIfPresent([Int].self, forKey: .hold) ?? []
        run = try c.decodeIfPresent([Int].self, forKey: .run) ?? []
        manual = try c.decodeIfPresent([Int].self, forKey: .manual) ?? []
        stopped = try c.decodeIfPresent(Bool.self, forKey: .stopped) ?? false
        holder = try c.decodeIfPresent(Int.self, forKey: .holder)
    }

    enum CodingKeys: String, CodingKey { case repo, add, order, hold, run, manual, stopped, holder }
}

/// One repo's queue.
public struct CIQueueRepoState: Sendable, Equatable {
    public var repo: String
    public var holder: CIQueueItem?
    public var holderReason: String?
    /// Every other open queued PR, in order.
    public var queue: [CIQueueItem]
    /// The queued PRs other than the holder whose `ci:full` is confirmed.
    public var toStrip: [Int]
    /// Queued PRs whose label list shows `ci:full` but whose label events
    /// say it came off: a stale read, not contention.
    public var unconfirmed: [Int]
    /// Open session PRs that aren't set to Ship, so without `crow:merge`:
    /// never touched. A person decides those.
    public var manualMerge: [CIQueueItem]
    /// Session PRs the operator lets run outside the queue.
    public var letRun: [CIQueueItem]
    public var done: [CIQueuePR]
    public var unreadable: [CIQueueEntry]

    /// The first ready PR in queue order.
    public var next: CIQueueItem? { queue.first { $0.ready } }
}

public enum CIQueuePolicy {
    /// The readiness reason of a PR without `crow:merge`.
    static let noMergeLabelReason = "no crow:merge"

    /// The holder rank: passed and not behind (it's merging) > running or
    /// pending > failed (the failure policy keeps it) > the suite didn't run.
    static func rank(_ pr: CIQueuePR) -> Int {
        switch pr.run?.state {
        case .success where pr.mergeState != "BEHIND": return 0
        case .failure: return 2
        case .skipped: return 3
        default: return 1
        }
    }

    public static func holderReason(_ pr: CIQueuePR) -> String {
        switch pr.run?.state {
        case .success where pr.mergeState != "BEHIND": return "its labeled run passed; it is merging"
        case .success: return "its labeled run passed, but it is behind its base and will run again"
        case .running: return "its labeled run is in progress"
        case .failure: return "its labeled run failed; the queue holds until a fix lands"
        case .skipped: return "labeled, but the suite did not run on its head"
        case .pending, .none: return "labeled; its run has not reported yet"
        }
    }

    /// Whether a repo's tracked PRs follow the CI Gate convention.
    public static func followsConvention(_ entries: [CIQueueEntry]) -> Bool {
        entries.contains { $0.facts?.showsConvention == true }
    }

    /// Build one repo's queue.
    ///
    /// - `keep`: the current holder (the controller's memory). It keeps the
    ///   label while it carries a confirmed `ci:full` and is still queued and
    ///   not held, even when another PR's suite is further along — the skill's
    ///   `normalize --keep {holder}` on `CONTENTION`.
    public static func build(
        repo: String, entries: [CIQueueEntry], controls: CIQueueControls?, keep: Int? = nil
    ) -> CIQueueRepoState {
        let hold = Set(controls?.hold ?? [])
        let letRunSet = Set(controls?.run ?? [])
        let order = controls?.order ?? []
        let readable = entries.filter { $0.facts != nil && $0.own }
        var seen = Set<Int>()
        let items: [CIQueueItem] = readable.compactMap { e in
            guard let pr = e.facts, seen.insert(pr.number).inserted else { return nil }
            return CIQueueItem(pr: pr, session: e.tracked.session, held: hold.contains(pr.number))
        }
        // A PR on Hold is never queued, whatever label it still carries.
        let queueable: (CIQueueItem) -> Bool = { $0.pr.mergeLabel && $0.session.mergeSetting != .hold }
        let open = items.filter { $0.pr.isOpen && queueable($0) && !letRunSet.contains($0.number) }
        let manual = items.filter { $0.pr.isOpen && !queueable($0) && !letRunSet.contains($0.number) }
        let letRun = items.filter { $0.pr.isOpen && letRunSet.contains($0.number) }

        var holder: CIQueueItem?
        if let keep, let kept = open.first(where: { $0.number == keep && $0.pr.labelConfirmed && !$0.held }) {
            holder = kept
        } else {
            holder = open
                .filter { $0.pr.labelConfirmed && $0.ready }
                .sorted {
                    let a = (rank($0.pr), $0.pr.labeledAt ?? .distantPast, $0.number)
                    let b = (rank($1.pr), $1.pr.labeledAt ?? .distantPast, $1.number)
                    return a < b
                }
                .first
        }
        let position: (Int) -> Int = { n in order.firstIndex(of: n) ?? Int.max }
        let queue = open.filter { $0.number != holder?.number }.sorted {
            let a = (position($0.number), $0.pr.createdAt ?? .distantPast, $0.number)
            let b = (position($1.number), $1.pr.createdAt ?? .distantPast, $1.number)
            return a < b
        }
        return CIQueueRepoState(
            repo: repo,
            holder: holder,
            holderReason: holder.map { holderReason($0.pr) },
            queue: queue,
            toStrip: queue.filter { $0.pr.labelConfirmed }.map(\.number),
            unconfirmed: queue.filter { $0.pr.fullLabel && !$0.pr.labelConfirmed }.map(\.number),
            manualMerge: manual,
            letRun: letRun,
            done: items.filter { !$0.pr.isOpen }.map(\.pr),
            unreadable: entries.filter { $0.facts == nil })
    }

    // MARK: Holder events

    /// What the holder needs: the retired skill's watcher, less the events the
    /// controller handles by re-building the queue (merged, closed,
    /// contention) and the one it detects from its own memory (label removed).
    public enum HolderEvent: Equatable, Sendable {
        /// The labeled suite failed on this head; Crow's respond-to-failed-
        /// checks dispatches the fix. Keep the label, wait.
        case ciFailed(sha: String, failed: [String])
        /// It failed and no new commit landed within the wait.
        case noFix(sha: String, failedFor: TimeInterval)
        /// Green for a while, not merged, behind its base: update the branch.
        case greenBehind(sha: String)
        /// Green for a while, not merged, for another reason.
        case stuckAfterGreen(sha: String, mergeState: String?, autoMergeArmed: Bool, greenFor: TimeInterval)
        /// `ci:full` is on, but the suite skipped on this head: relabel.
        case suiteNotRun(sha: String)
    }

    public struct Timing: Sendable, Equatable {
        public var noFixAfter: TimeInterval
        public var stuckAfter: TimeInterval
        public var skipGrace: TimeInterval

        public init(noFixAfter: TimeInterval = 2700, stuckAfter: TimeInterval = 900, skipGrace: TimeInterval = 120) {
            self.noFixAfter = noFixAfter
            self.stuckAfter = stuckAfter
            self.skipGrace = skipGrace
        }
    }

    /// The holder's event at `now`, or nil while it only needs waiting on.
    /// `keepWaitingSince`: when the operator last answered "keep waiting" on
    /// this head's failure; the no-fix wait restarts from then.
    public static func holderEvent(
        _ pr: CIQueuePR, now: Date, timing: Timing = Timing(), keepWaitingSince: Date? = nil
    ) -> HolderEvent? {
        guard pr.isOpen, let run = pr.run else { return nil }
        let doneFor = run.completedAt.map { now.timeIntervalSince($0) } ?? 0
        switch run.state {
        case .failure:
            let waitFor = keepWaitingSince.map { now.timeIntervalSince($0) } ?? doneFor
            if waitFor >= timing.noFixAfter { return .noFix(sha: pr.head, failedFor: doneFor) }
            return .ciFailed(sha: pr.head, failed: run.failedChecks)
        case .success where doneFor >= timing.stuckAfter:
            if pr.mergeState == "BEHIND" { return .greenBehind(sha: pr.head) }
            return .stuckAfterGreen(
                sha: pr.head, mergeState: pr.mergeState, autoMergeArmed: pr.autoMergeArmed, greenFor: doneFor)
        case .skipped where doneFor >= timing.skipGrace:
            return .suiteNotRun(sha: pr.head)
        default:
            return nil
        }
    }

    /// Advance waits for the new head's own unlabeled run of the gated
    /// workflow to start before it labels, so that run predates the label and
    /// its fail-closed `CI Gate` is never counted. With the gated workflow
    /// unknown, any run does.
    public static func headRunStarted(_ pr: CIQueuePR, gated: [String]) -> Bool {
        gated.isEmpty ? pr.headRuns > 0 : pr.headWorkflows.contains { gated.contains($0) }
    }
}
