import XCTest
import CrowCore
@testable import CrowProvider

/// CROW-1609: the GitHub backend reads an issue's sub-issue parent and
/// sub-issue progress, so the board can group tickets under their epic — and a
/// GitHub with no sub-issues in its schema still gets a board, without epics.
final class GitHubSubIssueParentTests: XCTestCase {

    // MARK: - Query

    func testIssuesQueriesAskForTheHierarchy() {
        for query in [GitHubTaskBackend.consolidatedIssuesQuery, GitHubTaskBackend.consolidatedIssuesQueryNoProjects] {
            // Both searches (open and closed) carry it.
            XCTAssertEqual(query.components(separatedBy: GitHubTaskBackend.issueHierarchyFields).count - 1, 2)
            XCTAssertTrue(query.contains("parent { number title url state repository { nameWithOwner }"))
        }
    }

    func testWithoutHierarchyStripsEveryHierarchyField() {
        let stripped = GitHubTaskBackend.withoutHierarchy(GitHubTaskBackend.consolidatedIssuesQuery)
        XCTAssertFalse(stripped.contains("parent"))
        XCTAssertFalse(stripped.contains("subIssuesSummary"))
        // The rest of the document is untouched.
        XCTAssertTrue(stripped.contains("projectItems(first: 10)"))
        XCTAssertTrue(stripped.contains("rateLimit { remaining limit resetAt cost }"))
    }

    func testIsMissingHierarchyFieldMatchesOnlyTheSchemaRefusal() {
        let refusal = #"{"errors":[{"extensions":{"code":"undefinedField","typeName":"Issue","fieldName":"subIssuesSummary"},"message":"Field 'subIssuesSummary' doesn't exist on type 'Issue'"}]}"#
        XCTAssertTrue(GitHubTaskBackend.isMissingHierarchyField(refusal))
        XCTAssertTrue(GitHubTaskBackend.isMissingHierarchyField("Field 'parent' doesn't exist on type 'Issue'"))
        XCTAssertFalse(GitHubTaskBackend.isMissingHierarchyField("Field 'bodyText' doesn't exist on type 'Issue'"))
        XCTAssertFalse(GitHubTaskBackend.isMissingHierarchyField("HTTP 401: Bad credentials"))
    }

    // MARK: - Parsing

    func testParsesTheSubIssueParent() {
        let searchObj: [String: Any] = ["nodes": [[
            "number": 1601, "title": "Board section", "url": "https://github.com/corveil/crow/issues/1601",
            "state": "OPEN", "repository": ["nameWithOwner": "corveil/crow"], "labels": ["nodes": []],
            "parent": [
                "number": 1600, "title": "Epics on the board",
                "url": "https://github.com/corveil/crow/issues/1600", "state": "OPEN",
                "repository": ["nameWithOwner": "corveil/crow"],
                "subIssuesSummary": ["total": 7, "completed": 3],
            ],
            "subIssuesSummary": ["total": 0, "completed": 0],
        ]]]
        let issue = GitHubTaskBackend.parseIssueNodes(searchObj, defaultState: "open")[0]
        XCTAssertEqual(issue.parentKey, "corveil/crow#1600")
        XCTAssertEqual(issue.parentSummary, "Epics on the board")
        XCTAssertEqual(issue.parentURL, "https://github.com/corveil/crow/issues/1600")
        XCTAssertEqual(issue.parentState, "open", "normalized like the issue's own state")
        XCTAssertEqual(issue.parentProgress, SubIssueProgress(completed: 3, total: 7))
        // No sub-issues of its own: not a parent, so no progress and not an epic.
        XCTAssertNil(issue.subIssueProgress)
        XCTAssertFalse(issue.isEpic)
    }

    func testParsesAClosedParent() {
        // CROW-1721: a sub-ticket still on the board whose epic was closed.
        let issue = GitHubTaskBackend.parseIssueNodes(["nodes": [[
            "number": 5617, "title": "Sub", "url": "https://github.com/acme/api/issues/5617",
            "state": "OPEN", "repository": ["nameWithOwner": "acme/api"],
            "parent": ["number": 5616, "title": "Done epic", "url": "https://github.com/acme/api/issues/5616",
                       "state": "CLOSED", "repository": ["nameWithOwner": "acme/api"]],
        ]]], defaultState: "open")[0]
        XCTAssertEqual(issue.state, "open")
        XCTAssertEqual(issue.parentState, "closed")
    }

    func testParentWithoutStateHasNoParentState() {
        // A parent node that doesn't carry `state` (an older payload) is left
        // nil, not defaulted: the board counts that epic as open.
        let issue = GitHubTaskBackend.parseIssueNodes(["nodes": [[
            "number": 5, "title": "Sub", "url": "https://github.com/a/b/issues/5",
            "repository": ["nameWithOwner": "a/b"],
            "parent": ["number": 4, "title": "Epic", "url": "https://github.com/a/b/issues/4"],
        ]]], defaultState: "closed")[0]
        XCTAssertNil(issue.parentState)
    }

    func testParentInAnotherRepoKeysOnThatRepo() {
        let issue = GitHubTaskBackend.parseIssueNodes(["nodes": [[
            "number": 5, "title": "Sub", "url": "https://github.com/acme/api/issues/5",
            "repository": ["nameWithOwner": "acme/api"],
            // No `repository` on the parent: the repo comes from its URL.
            "parent": ["number": 12, "title": "Platform epic", "url": "https://github.com/acme/platform/issues/12"],
        ]]], defaultState: "open")[0]
        XCTAssertEqual(issue.parentKey, "acme/platform#12")
        XCTAssertNil(issue.parentProgress)
    }

    func testIssueWithoutParentHasNoEpicFields() {
        let issue = GitHubTaskBackend.parseIssueNodes(["nodes": [[
            "number": 9, "title": "Loose", "url": "https://github.com/a/b/issues/9",
            "repository": ["nameWithOwner": "a/b"], "parent": NSNull(),
        ]]], defaultState: "open")[0]
        XCTAssertNil(issue.parentKey)
        XCTAssertNil(issue.parentSummary)
        XCTAssertNil(issue.parentURL)
        XCTAssertNil(issue.parentState)
        XCTAssertNil(issue.parentProgress)
    }

    func testEpicLabelledIssueWithSubIssuesIsAnEpic() {
        let issue = GitHubTaskBackend.parseIssueNodes(["nodes": [[
            "number": 1600, "title": "Epics on the board", "url": "https://github.com/corveil/crow/issues/1600",
            "repository": ["nameWithOwner": "corveil/crow"],
            "labels": ["nodes": [["name": "epic", "color": "5319e7"]]],
            "subIssuesSummary": ["total": 4, "completed": 1],
        ]]], defaultState: "open")[0]
        XCTAssertEqual(issue.subIssueProgress, SubIssueProgress(completed: 1, total: 4))
        XCTAssertTrue(issue.isEpic)
    }

    func testProgressIsClampedToTheTotal() {
        XCTAssertEqual(
            GitHubTaskBackend.parseSubIssueProgress(["total": 2, "completed": 5]),
            SubIssueProgress(completed: 2, total: 2))
        XCTAssertNil(GitHubTaskBackend.parseSubIssueProgress(["total": 0, "completed": 0]))
        XCTAssertNil(GitHubTaskBackend.parseSubIssueProgress(nil))
    }

    // MARK: - listAssigned

    func testListAssignedCarriesTheParent() async throws {
        let fake = FakeShellRunner()
        fake.responses = [.success("""
        {"data":{
          "openIssues":{"nodes":[
            {"number":1601,"title":"Sub","url":"https://github.com/corveil/crow/issues/1601","state":"OPEN",
             "repository":{"nameWithOwner":"corveil/crow"},"labels":{"nodes":[]},
             "parent":{"number":1600,"title":"Epic","url":"https://github.com/corveil/crow/issues/1600","state":"CLOSED",
                       "repository":{"nameWithOwner":"corveil/crow"},"subIssuesSummary":{"total":2,"completed":1}},
             "subIssuesSummary":{"total":0,"completed":0}}
          ]},
          "closedIssues":{"issueCount":0,"nodes":[]}
        }}
        """)]
        let listing = try await GitHubTaskBackend(shellRunner: fake).listAssigned()
        XCTAssertEqual(listing.open.first?.parentKey, "corveil/crow#1600")
        XCTAssertEqual(listing.open.first?.parentState, "closed")
        XCTAssertEqual(listing.open.first?.parentProgress, SubIssueProgress(completed: 1, total: 2))
        XCTAssertEqual(fake.calls.count, 1)
        let query = fake.calls[0].args.first { $0.hasPrefix("query=") } ?? ""
        XCTAssertTrue(query.contains("parent { number title url state "), "the read asks the parent for its state")
    }

    func testListAssignedRetriesWithoutHierarchyWhenTheSchemaLacksIt() async throws {
        let fake = FakeShellRunner()
        fake.responses = [
            .failure(ShellRunnerError.nonZeroExit(
                exitCode: 1,
                output: #"{"errors":[{"extensions":{"code":"undefinedField"},"message":"Field 'parent' doesn't exist on type 'Issue'"}]}"#)),
            .success("""
            {"data":{
              "openIssues":{"nodes":[
                {"number":3,"title":"Still listed","url":"https://github.com/a/b/issues/3","state":"OPEN",
                 "repository":{"nameWithOwner":"a/b"},"labels":{"nodes":[]}}
              ]},
              "closedIssues":{"nodes":[]}
            }}
            """),
        ]
        let listing = try await GitHubTaskBackend(shellRunner: fake).listAssigned()
        XCTAssertEqual(listing.open.map(\.title), ["Still listed"])
        XCTAssertNil(listing.open.first?.parentKey)
        XCTAssertEqual(fake.calls.count, 2)
        let retryQuery = fake.calls[1].args.first { $0.hasPrefix("query=") } ?? ""
        XCTAssertFalse(retryQuery.contains("subIssuesSummary"), "the retry drops the hierarchy fields")
        XCTAssertTrue(retryQuery.contains("projectItems"), "and keeps the rest of the query")
    }

    func testOtherFailuresAreNotRetriedWithoutHierarchy() async {
        let fake = FakeShellRunner()
        fake.responses = [.failure(ShellRunnerError.nonZeroExit(exitCode: 1, output: "HTTP 401: Bad credentials"))]
        do {
            _ = try await GitHubTaskBackend(shellRunner: fake).listAssigned()
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(fake.calls.count, 1)
        }
    }
}
