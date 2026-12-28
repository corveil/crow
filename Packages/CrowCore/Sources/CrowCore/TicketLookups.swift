import Foundation

// `AppState.assignedIssue(for:)` and `linkedSession(for:)` scan the whole board
// or every session for one answer. A caller that asks once per session or once
// per issue (`list-sessions`, `list-tickets`) takes one of these instead.
//
// Each is a snapshot of the state it was built from. Build it where you use it,
// in the same main-actor turn, and don't keep it: nothing refreshes it.

/// ``AppState/assignedIssue(for:)`` for many sessions, with the board read once.
@MainActor
public struct AssignedIssueLookup {
    private let appState: AppState
    private let issues: [AssignedIssue]
    /// Where the first issue with each URL is in `issues`.
    private var firstByURL: [String: Int] = [:]
    /// Where the first Jira issue with each key is in `issues`.
    private var firstByJiraKey: [String: Int] = [:]

    init(appState: AppState) {
        self.appState = appState
        issues = appState.assignedIssues
        firstByURL.reserveCapacity(issues.count)
        for (index, issue) in issues.enumerated() {
            if firstByURL[issue.url] == nil { firstByURL[issue.url] = index }
            if let key = TicketKey.jira(of: issue), firstByJiraKey[key] == nil { firstByJiraKey[key] = index }
        }
    }

    public func issue(for session: Session) -> AssignedIssue? {
        guard let url = session.effectiveTicketURL(from: appState.links(for: session.id)) else { return nil }
        // A Jira board can hold both a URL match and a key match: the scan
        // returns whichever comes first on the board.
        let byKey = firstByJiraKey.isEmpty ? nil : TicketKey.jira(from: url).flatMap { firstByJiraKey[$0] }
        return TicketKey.first(firstByURL[url], byKey).map { issues[$0] }
    }
}

/// ``AppState/linkedSession(for:)`` for many issues, with the sessions read once.
@MainActor
public struct LinkedSessionLookup {
    private let sessions: [Session]
    /// Where the first session with each ticket URL is in `sessions`.
    private var firstByURL: [String: Int] = [:]
    /// Where the first session with each Jira key is in `sessions`.
    private var firstByJiraKey: [String: Int] = [:]

    init(appState: AppState) {
        sessions = appState.linkableSessions
        for (index, session) in sessions.enumerated() {
            guard let url = session.effectiveTicketURL(from: appState.links(for: session.id)) else { continue }
            if firstByURL[url] == nil { firstByURL[url] = index }
            if let key = TicketKey.jira(from: url), firstByJiraKey[key] == nil { firstByJiraKey[key] = index }
        }
    }

    public func session(for issue: AssignedIssue) -> Session? {
        let byKey = firstByJiraKey.isEmpty ? nil : TicketKey.jira(of: issue).flatMap { firstByJiraKey[$0] }
        return TicketKey.first(firstByURL[issue.url], byKey).map { sessions[$0] }
    }
}

private enum TicketKey {
    /// The Jira key in `url`. Lowercased, since keys match without regard to case.
    static func jira(from url: String) -> String? {
        Validation.jiraKey(from: url)?.lowercased()
    }

    /// The key an issue matches by. Only Jira issues match by key: GitHub and
    /// GitLab match by exact URL (#533).
    static func jira(of issue: AssignedIssue) -> String? {
        issue.provider == .jira ? jira(from: issue.url) : nil
    }

    /// The earlier of two positions.
    static func first(_ a: Int?, _ b: Int?) -> Int? {
        guard let a, let b else { return a ?? b }
        return min(a, b)
    }
}
