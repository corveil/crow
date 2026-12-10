import Foundation

/// A GitHub/GitLab issue assigned to the current user.
public struct AssignedIssue: Identifiable, Codable, Sendable {
    public let id: String           // "github:org/repo#123" or "gitlab:host:org/repo#123"
    public var number: Int
    public var title: String
    public var state: String        // "open", "closed"
    public var url: String
    public var repo: String         // "org/repo"
    public var labels: [LabelInfo]
    public var provider: Provider
    /// PR number linked via closing issue references, if any.
    public var prNumber: Int?
    /// URL of the linked pull request, if any.
    public var prURL: String?
    public var updatedAt: Date?
    /// Normalized ticket priority (#696, ADR 0008 follow-up 8). Only Jira
    /// surfaces one today; nil for GitHub/GitLab/Corveil issues and for
    /// records persisted before this field existed.
    public var priority: TicketPriority?
    /// Raw tracker priority name (e.g. Jira "Critical"), preserved so custom
    /// priority schemes that normalize to `.unknown` stay inspectable.
    public var priorityName: String?
    /// Epic/parent work-item key: Jira's unified `parent` field (`PROJ-100`),
    /// or a GitHub issue's sub-issue parent as `org/repo#N` (CROW-1609). The
    /// ticket board groups sub-tickets under their epic by it; the v1
    /// alignment weight still ignores it.
    public var parentKey: String?
    /// Epic/parent summary, when the tracker provides it.
    public var parentSummary: String?
    /// Link to the epic/parent (CROW-1609). nil when the tracker gives no URL.
    public var parentURL: String?
    /// The epic/parent's own state, normalized like `state` (`open` /
    /// `closed`), so the board can tell a closed epic from an open one
    /// (CROW-1721). nil when the tracker doesn't report it (Jira, GitLab); the
    /// board then counts the epic as open.
    public var parentState: String?
    /// The parent's sub-issue progress, counted over *all* its sub-issues, not
    /// only the ones on this board (GitHub `subIssuesSummary`, CROW-1609). nil
    /// when the tracker doesn't report it (Jira, GitLab).
    public var parentProgress: SubIssueProgress?
    /// This issue's own sub-issue progress (CROW-1609). nil when it has no
    /// sub-issues or the tracker doesn't report them.
    public var subIssueProgress: SubIssueProgress?
    /// Pipeline status from the GitHub/GitLab project board.
    public var projectStatus: TicketStatus
    /// Issue body, server-capped to bound the board payload (#751). Plain text
    /// (GitHub `bodyText` / GitLab `description`); nil for records fetched
    /// before this field existed.
    public var body: String?
    /// Login/username of the issue author (#751).
    public var author: String?
    /// When the issue was opened (#751).
    public var createdAt: Date?
    /// Number of comments/notes on the issue (#751).
    public var commentsCount: Int?
    /// Normalized linked-PR state — "draft" / "open" / "merged" / "closed"
    /// (#751). nil when no PR is linked.
    public var prState: String?
    /// CI check rollup for the linked PR — "SUCCESS" / "FAILURE" / "PENDING" /
    /// "ERROR" / … (#751). nil when no PR or no checks.
    public var checksState: String?
    /// Names of failing CI checks on the linked PR, for the checks tooltip (#751).
    public var failedCheckNames: [String]?
    /// Count of merge requests referencing this issue (GitLab `merge_requests_count`).
    /// **Not** part of the board payload — an in-memory hint used only to skip the
    /// per-issue related-MR lookup when it's zero, bounding GitLab poll fan-out
    /// (#751). nil when unknown (GitHub, or older records).
    public var mergeRequestsCount: Int?

    public init(
        id: String, number: Int, title: String, state: String,
        url: String, repo: String, labels: [LabelInfo] = [],
        provider: Provider, prNumber: Int? = nil, prURL: String? = nil,
        updatedAt: Date? = nil, priority: TicketPriority? = nil,
        priorityName: String? = nil, parentKey: String? = nil,
        parentSummary: String? = nil, parentURL: String? = nil,
        parentState: String? = nil,
        parentProgress: SubIssueProgress? = nil, subIssueProgress: SubIssueProgress? = nil,
        projectStatus: TicketStatus = .unknown,
        body: String? = nil, author: String? = nil, createdAt: Date? = nil,
        commentsCount: Int? = nil, prState: String? = nil,
        checksState: String? = nil, failedCheckNames: [String]? = nil,
        mergeRequestsCount: Int? = nil
    ) {
        self.id = id
        self.number = number
        self.title = title
        self.state = state
        self.url = url
        self.repo = repo
        self.labels = labels
        self.provider = provider
        self.prNumber = prNumber
        self.prURL = prURL
        self.updatedAt = updatedAt
        self.priority = priority
        self.priorityName = priorityName
        self.parentKey = parentKey
        self.parentSummary = parentSummary
        self.parentURL = parentURL
        self.parentState = parentState
        self.parentProgress = parentProgress
        self.subIssueProgress = subIssueProgress
        self.projectStatus = projectStatus
        self.body = body
        self.author = author
        self.createdAt = createdAt
        self.commentsCount = commentsCount
        self.prState = prState
        self.checksState = checksState
        self.failedCheckNames = failedCheckNames
        self.mergeRequestsCount = mergeRequestsCount
    }
}

extension AssignedIssue {
    /// The label that marks an issue as an epic (CROW-1609), matched
    /// case-insensitively. `/crow-diagnose` files epics with it.
    public static let epicLabel = "epic"

    /// Whether this issue is an epic in its own right: labelled `epic` and
    /// with at least one sub-issue (CROW-1609). An issue that is only some
    /// board ticket's parent is grouped as an epic by the board without this.
    public var isEpic: Bool {
        guard let progress = subIssueProgress, progress.total > 0 else { return false }
        return labels.contains { $0.name.caseInsensitiveCompare(Self.epicLabel) == .orderedSame }
    }
}

/// How many of an issue's sub-issues are done (CROW-1609).
public struct SubIssueProgress: Codable, Sendable, Equatable {
    public var completed: Int
    public var total: Int

    public init(completed: Int, total: Int) {
        self.completed = completed
        self.total = total
    }
}
