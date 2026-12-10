import Foundation
import Testing
@testable import CrowCore

// MARK: - AssignedIssue Tests

@Test func assignedIssueCodableRoundTrip() throws {
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let issue = AssignedIssue(
        id: "github:corveil/crow#64",
        number: 64,
        title: "Expand test coverage",
        state: "open",
        url: "https://github.com/corveil/crow/issues/64",
        repo: "corveil/crow",
        labels: [LabelInfo(name: "enhancement", color: "a2eeef"), LabelInfo(name: "testing")],
        provider: .github,
        prNumber: 100,
        prURL: "https://github.com/corveil/crow/pull/100",
        updatedAt: date,
        projectStatus: .inProgress
    )
    let data = try JSONEncoder().encode(issue)
    let decoded = try JSONDecoder().decode(AssignedIssue.self, from: data)
    #expect(decoded.id == "github:corveil/crow#64")
    #expect(decoded.number == 64)
    #expect(decoded.title == "Expand test coverage")
    #expect(decoded.state == "open")
    #expect(decoded.labels == [LabelInfo(name: "enhancement", color: "a2eeef"), LabelInfo(name: "testing")])
    #expect(decoded.provider == .github)
    #expect(decoded.prNumber == 100)
    #expect(decoded.prURL == "https://github.com/corveil/crow/pull/100")
    #expect(decoded.updatedAt == date)
    #expect(decoded.projectStatus == .inProgress)
}

@Test func assignedIssueCodableNilOptionals() throws {
    let issue = AssignedIssue(
        id: "gitlab:host:org/repo#5",
        number: 5,
        title: "Bug",
        state: "open",
        url: "https://gitlab.com/org/repo/-/issues/5",
        repo: "org/repo",
        provider: .gitlab
    )
    let data = try JSONEncoder().encode(issue)
    let decoded = try JSONDecoder().decode(AssignedIssue.self, from: data)
    #expect(decoded.prNumber == nil)
    #expect(decoded.prURL == nil)
    #expect(decoded.updatedAt == nil)
}

@Test func assignedIssueDefaultProjectStatus() {
    let issue = AssignedIssue(
        id: "github:o/r#1", number: 1, title: "T", state: "open",
        url: "u", repo: "o/r", provider: .github
    )
    #expect(issue.projectStatus == .unknown)
}

// #696: priority + epic/parent ride the model as additive optionals.

@Test func assignedIssueRoundTripsPriorityAndParent() throws {
    let issue = AssignedIssue(
        id: "jira:MAXX-1", number: 1, title: "T", state: "open",
        url: "https://acme.atlassian.net/browse/MAXX-1", repo: "MAXX",
        provider: .jira,
        priority: .high, priorityName: "Critical",
        parentKey: "MAXX-100", parentSummary: "Q3 latency epic"
    )
    let data = try JSONEncoder().encode(issue)
    let decoded = try JSONDecoder().decode(AssignedIssue.self, from: data)
    #expect(decoded.priority == .high)
    #expect(decoded.priorityName == "Critical")
    #expect(decoded.parentKey == "MAXX-100")
    #expect(decoded.parentSummary == "Q3 latency epic")
}

@Test func assignedIssueLegacyJSONWithoutAlignmentFieldsDecodes() throws {
    // Persisted AppState predating #696 has none of the new keys; synthesized
    // Codable must surface them as nil, not fail.
    let json: [String: Any] = [
        "id": "github:o/r#7",
        "number": 7,
        "title": "Legacy",
        "state": "open",
        "url": "https://github.com/o/r/issues/7",
        "repo": "o/r",
        "labels": [],
        "provider": "github",
        "projectStatus": "In Progress",
    ]
    let data = try JSONSerialization.data(withJSONObject: json)
    let decoded = try JSONDecoder().decode(AssignedIssue.self, from: data)
    #expect(decoded.priority == nil)
    #expect(decoded.priorityName == nil)
    #expect(decoded.parentKey == nil)
    #expect(decoded.parentSummary == nil)
    #expect(decoded.projectStatus == .inProgress)
}

// CROW-1609: epics — the parent's URL and progress, the issue's own sub-issue
// progress, and `isEpic`.

@Test func assignedIssueRoundTripsEpicFields() throws {
    let issue = AssignedIssue(
        id: "github:corveil/crow#1601", number: 1601, title: "Sub", state: "open",
        url: "https://github.com/corveil/crow/issues/1601", repo: "corveil/crow",
        provider: .github,
        parentKey: "corveil/crow#1600", parentSummary: "Epics on the board",
        parentURL: "https://github.com/corveil/crow/issues/1600", parentState: "closed",
        parentProgress: SubIssueProgress(completed: 3, total: 7),
        subIssueProgress: SubIssueProgress(completed: 1, total: 2)
    )
    let decoded = try JSONDecoder().decode(AssignedIssue.self, from: JSONEncoder().encode(issue))
    #expect(decoded.parentKey == "corveil/crow#1600")
    #expect(decoded.parentURL == "https://github.com/corveil/crow/issues/1600")
    #expect(decoded.parentState == "closed")
    #expect(decoded.parentProgress == SubIssueProgress(completed: 3, total: 7))
    #expect(decoded.subIssueProgress == SubIssueProgress(completed: 1, total: 2))
}

@Test func assignedIssueLegacyJSONWithoutEpicFieldsDecodes() throws {
    // Persisted AppState predating CROW-1609 has none of the epic keys.
    let json: [String: Any] = [
        "id": "github:o/r#7", "number": 7, "title": "Legacy", "state": "open",
        "url": "https://github.com/o/r/issues/7", "repo": "o/r", "labels": [],
        "provider": "github", "projectStatus": "Backlog",
    ]
    let decoded = try JSONDecoder().decode(
        AssignedIssue.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(decoded.parentURL == nil)
    #expect(decoded.parentState == nil)
    #expect(decoded.parentProgress == nil)
    #expect(decoded.subIssueProgress == nil)
    #expect(decoded.isEpic == false)
}

@Test func isEpicNeedsTheEpicLabelAndSubIssues() {
    func issue(labels: [String], subIssues: SubIssueProgress?) -> AssignedIssue {
        AssignedIssue(
            id: "github:o/r#1", number: 1, title: "T", state: "open", url: "u", repo: "o/r",
            labels: labels.map { LabelInfo(name: $0) }, provider: .github,
            subIssueProgress: subIssues)
    }
    let some = SubIssueProgress(completed: 0, total: 3)
    #expect(issue(labels: ["epic"], subIssues: some).isEpic)
    #expect(issue(labels: ["Epic"], subIssues: some).isEpic, "the label matches case-insensitively")
    #expect(!issue(labels: ["epic"], subIssues: nil).isEpic, "an epic label alone isn't enough")
    #expect(!issue(labels: ["epic"], subIssues: SubIssueProgress(completed: 0, total: 0)).isEpic)
    #expect(!issue(labels: ["enhancement"], subIssues: some).isEpic, "sub-issues alone aren't enough")
}
