import Foundation

/// What kind of session this is. Multiple `.manager` sessions can coexist;
/// the one with `AppState.managerSessionID` is the back-compat "primary".
///
/// `CaseIterable` because these double as the roles of `AppConfig.agentsByKind`
/// (CROW-811): `allCases` drives the per-role agent resolution `crow agents list`
/// reports, the role names in its rejection messages, and — via ArgumentParser's
/// conditional `ExpressibleByArgument` — the values `crow agents set --clear`
/// lists in `--help`. Declaration order is that surface's display order.
public enum SessionKind: String, Codable, Sendable, CaseIterable {
    case work    // Normal development session (default)
    case review  // PR review session
    case job     // Session spun up by a scheduled job (CROW-317)
    case manager // Orchestration session running Claude Code in the devRoot
}

/// Status of a development session.
///
/// `CaseIterable` so the MCP tool schemas can be checked against the real set
/// rather than a hand-copied list (CROW-1004) — `MCPLedgerExportTests` pins the two
/// equal, so adding a status here surfaces in the schema instead of silently
/// becoming a value `list_sessions --status` rejects.
public enum SessionStatus: String, Codable, Sendable, CaseIterable {
    case active
    /// An older Crow's word for a session set aside. Still accepted, never
    /// stored: it means snoozed with no end time (crow#1987).
    case paused
    case inReview
    case completed
    case archived
}

/// Git provider type.
///
/// Per ADR 0005 a "provider" is really two independent axes — a task tracker
/// (where the work-unit lives) and a code host (where the PR lives). `.jira` is
/// a **task-only** provider (no embedded git): a Jira-tasked session pairs with
/// a GitHub/GitLab `CodeBackend` via `Session.codeProvider`.
public enum Provider: String, Codable, Sendable, CaseIterable {
    case github
    case gitlab
    case jira

    /// Task-only providers have no code/VCS surface (`ProviderManager.codeBackend`
    /// returns `nil`). A session tracked by one of these resolves its code
    /// operations through `Session.codeProvider` instead.
    public var isTaskOnly: Bool {
        switch self {
        case .jira: return true
        case .github, .gitlab: return false
        }
    }
}

/// Type of link associated with a session.
public enum LinkType: String, Codable, Sendable {
    case ticket
    case pr
    case repo
    case custom
}

/// What a link is to its session (crow#1757).
///
/// - `primary`: the links that say what the session *is*: its ticket, its PR,
///   its repo. Status, the board, auto-merge, auto-rebase and auto-complete
///   read these, and they are the chips in the session header.
/// - `secondary`: pages the session produced or pointed at, such as a
///   dashboard, a docs page or a CI run. Kept apart, shown in the Artifacts
///   strip, and read by no controller. A secondary link is always `custom`.
///
/// `SessionLink.role` stores it, optional so a `store.json` from before
/// crow#1757 decodes with every link primary.
public enum LinkRole: String, Codable, Sendable, CaseIterable {
    case primary
    case secondary
}

/// Coding-agent activity state as inferred from hook events.
public enum AgentActivityState: String, Codable, Sendable {
    case idle
    case working
    case waiting
    case done
}

/// Terminal surface lifecycle state.
public enum TerminalReadiness: String, Codable, Sendable, Comparable {
    case failed           // createSurface() exhausted retries; UI shows error overlay with Retry
    case uninitialized    // Surface exists but createSurface() not called
    case surfaceCreated   // Web surface loaded, shell process spawning
    case timedOut         // Sentinel never appeared within the readiness budget; UI shows Retry
    case shellReady       // Shell prompt detected (probe file appeared)
    case agentLaunched    // Agent launch command has been sent

    private var sortOrder: Int {
        switch self {
        case .failed: -1
        case .uninitialized: 0
        case .surfaceCreated: 1
        case .timedOut: 2
        case .shellReady: 3
        case .agentLaunched: 4
        }
    }

    public static func < (lhs: TerminalReadiness, rhs: TerminalReadiness) -> Bool {
        lhs.sortOrder < rhs.sortOrder
    }
}

/// Pipeline status for a ticket, derived from project board fields.
public enum TicketStatus: String, Codable, Sendable, CaseIterable {
    case backlog    = "Backlog"
    case ready      = "Ready"
    case inProgress = "In Progress"
    case inReview   = "In Review"
    case done       = "Done"
    case unknown    = "Unknown"

    /// The pipeline stages shown in the UI (including Done).
    public static let pipelineStatuses: [TicketStatus] = [.backlog, .ready, .inProgress, .inReview, .done]

    /// Fallback status label applied to issues that aren't on a Project board
    /// (#706). Presence of this label ⇒ the ticket is In Review; the
    /// Projects-v2 Status field stays authoritative whenever the issue IS on
    /// a board, and the label is ignored there.
    public static let inReviewFallbackLabel = "crow:in-review"

    /// Sibling of `inReviewFallbackLabel` for In Progress (#790). Applied on
    /// session start when the issue has no board; mutually exclusive with the
    /// in-review label (In Review wins if both are somehow present).
    public static let inProgressFallbackLabel = "crow:in-progress"

    /// The no-project fallback status labels, in pipeline order.
    public static let fallbackStatusLabels = [inProgressFallbackLabel, inReviewFallbackLabel]

    /// The fallback label that encodes `self`, or nil for statuses that carry
    /// no label (Done is signaled by closing the issue; Backlog/Ready have no
    /// off-board representation).
    public var fallbackStatusLabel: String? {
        switch self {
        case .inProgress: return TicketStatus.inProgressFallbackLabel
        case .inReview:   return TicketStatus.inReviewFallbackLabel
        default:          return nil
        }
    }

    /// Initialize from a GitHub/GitLab project board status name (case-insensitive).
    public init(projectBoardName name: String) {
        switch name.lowercased().trimmingCharacters(in: .whitespaces) {
        case "backlog": self = .backlog
        case "ready", "todo", "to do": self = .ready
        case "in progress", "doing", "active": self = .inProgress
        case "in review", "review": self = .inReview
        case "done", "closed", "complete", "completed": self = .done
        default: self = .unknown
        }
    }

    /// The built-in Crow→Jira workflow status name for this pipeline status, used
    /// as the fallback when a workspace has no per-project override (#523). Raw
    /// values already match common Jira names ("In Progress", "In Review", "Done",
    /// "Backlog"); only `.ready` needs a Jira-flavored alias ("To Do"). Surfaced
    /// in CrowCore so both the Settings UI (placeholders) and `JiraTaskBackend`
    /// (the live transition) share one source of truth.
    public var defaultJiraStatusName: String {
        switch self {
        case .ready: return "To Do"
        case .backlog, .inProgress, .inReview, .done, .unknown:
            return rawValue
        }
    }
}

/// Sort order options for the ticket board.
public enum TicketSortOrder: String, CaseIterable, Sendable {
    case updatedDesc = "Recently Updated"
    case updatedAsc  = "Oldest Updated"
    case titleAsc    = "Title A–Z"
    case titleDesc   = "Title Z–A"
    case numberDesc  = "Newest"
    case numberAsc   = "Oldest"
}
