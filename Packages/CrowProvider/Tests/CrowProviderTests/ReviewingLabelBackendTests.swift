import XCTest
import CrowCore
@testable import CrowProvider

final class ReviewingLabelBackendTests: XCTestCase {
    private let sha = String(repeating: "a1", count: 20)

    private func status(_ description: String, by login: String = "ada", on pr: Int = 1) -> [String: Any] {
        ["__typename": "StatusContext", "context": "crow/reviewing", "state": "SUCCESS",
         "createdAt": "2026-09-01T00:00:00Z", "description": description, "creator": ["login": login],
         "targetUrl": "https://github.com/acme/app/pull/\(pr)#crow-reviewing-m1"]
    }

    private func node(_ contexts: [[String: Any]], rollup: String = "SUCCESS") -> [String: Any] {
        ["number": 1, "url": "https://github.com/acme/app/pull/1", "state": "OPEN",
         "statusCheckRollup": ["state": rollup, "contexts": ["nodes": contexts]]]
    }

    // MARK: The status (crow#1975)

    /// `success` both times: a `pending` status makes GitHub call the PR
    /// `UNSTABLE`. No call here touches a label.
    func testTheStatusAlwaysPassesAndGoesOnTheHeadInTheBaseRepo() async throws {
        let fake = FakeShellRunner()
        let backend = GitHubCodeBackend(shellRunner: fake)
        let url = "https://github.com/acme/app/pull/9"

        try await backend.setReviewingStatus(prURL: url, headSHA: sha, machine: "m1", inProgress: true)
        try await backend.setReviewingStatus(prURL: url, headSHA: sha, machine: "m1", inProgress: false)

        for (call, description) in zip(fake.calls, ["Review in progress", "Review finished"]) {
            XCTAssertEqual(call.args, [
                "gh", "api", "--hostname", "github.com", "--method", "POST", "repos/acme/app/statuses/\(sha)",
                "-f", "state=success", "-f", "context=crow/reviewing", "-f", "description=\(description)",
                "-f", "target_url=\(url)#crow-reviewing-m1",
            ])
            XCTAssertEqual(call.cwd, NSTemporaryDirectory())
        }
        XCTAssertEqual(fake.calls.count, 2)
    }

    func testReviewingStatusReadsTheHeadAndTheRunningReview() throws {
        func parse(_ status: String) throws -> ReviewingStatus {
            try GitHubCodeBackend.parseReviewingStatus("""
            {"data":{"repository":{"pullRequest":{"head":{"nodes":[
              {"commit":{"oid":"\(sha)","status":\(status)}}]}}}}}
            """)
        }
        let running = #"{"context":{"context":"crow/reviewing","description":"Review in progress","creator":{"login":"bob"},"targetUrl":"https://github.com/acme/app/pull/9#crow-reviewing-m2"}}"#
        XCTAssertEqual(try parse(running), ReviewingStatus(
            headSHA: sha, running: .init(reviewer: "bob", prURL: "https://github.com/acme/app/pull/9", machine: "m2")))
        let finished = running.replacingOccurrences(of: "in progress", with: "finished")
        for none in ["null", #"{"context":null}"#, finished] { XCTAssertNil(try parse(none).running) }
        XCTAssertThrowsError(try GitHubCodeBackend.parseReviewingStatus(#"{"data":{"repository":null}}"#))
    }

    /// Read from the head commit, not the rollup: a head with more than a page
    /// of check runs can leave the status off that page.
    func testAPolledPRSaysWhoIsReviewingFromTheHeadCommit() {
        func reviewer(_ status: [String: Any]) -> String? {
            let run: [String: Any] = ["__typename": "CheckRun", "name": "Test", "status": "COMPLETED", "conclusion": "SUCCESS"]
            var pr = node(Array(repeating: run, count: GitHubCodeBackend.rollupContextsPageSize))
            pr["head"] = ["nodes": [["commit": ["oid": sha, "status": ["context": status]] as [String: Any]]]]
            return GitHubCodeBackend.parsePRNode(pr)?.reviewingStatus?.reviewer
        }
        XCTAssertEqual(reviewer(status("Review in progress")), "ada")
        XCTAssertNil(reviewer(status("Review finished")))
    }

    func testTheStatusAloneIsNotACheck() {
        let onlyReviewing = GitHubCodeBackend.parsePRNode(node([status("Review in progress")]))
        XCTAssertEqual(onlyReviewing?.checksState, "", "no CI has reported, so nothing passed")
        XCTAssertEqual(onlyReviewing?.anyCheckPending, false)

        let ci: [String: Any] = ["__typename": "CheckRun", "name": "Test", "status": "COMPLETED", "conclusion": "SUCCESS"]
        XCTAssertEqual(GitHubCodeBackend.parsePRNode(node([status("Review in progress"), ci]))?.checksState, "SUCCESS")
        XCTAssertEqual(
            GitHubCodeBackend.parsePRNode(node([status("Review in progress"), ci], rollup: "PENDING"))?.checksState,
            "PENDING")
    }

    func testABoardRowReadsTheStatusFirstAndAnOlderBuildsLabelNext() {
        func row(status: [String: Any]?, labeled: Bool) -> ReviewRequest? {
            var node: [String: Any] = [
                "number": 1, "title": "t", "url": "https://github.com/acme/app/pull/1",
                "timelineItems": ["nodes": [["actor": ["login": "old"], "label": ["name": "crow:reviewing"]]]],
                "labels": ["nodes": labeled ? [["name": "crow:reviewing"]] : []],
            ]
            node["head"] = ["nodes": [["commit": ["oid": sha, "status": ["context": status ?? NSNull()] as [String: Any]]]]]
            return GitHubCodeBackend.parseReviewRequests(["nodes": [node]], viewerLogin: "me").first
        }
        let both = row(status: status("Review in progress"), labeled: true)
        XCTAssertEqual(both?.reviewingBy, "ada")
        XCTAssertEqual(both?.reviewingStatus?.reviewer, "ada")
        let old = row(status: nil, labeled: true)
        XCTAssertEqual(old?.reviewingBy, "old")
        XCTAssertNil(old?.reviewingStatus)
        XCTAssertNil(row(status: status("Review finished"), labeled: false)?.reviewingBy)
        // Another PR with the same head: not this row's reviewer, but still read.
        let shared = row(status: status("Review in progress", on: 2), labeled: false)
        XCTAssertNil(shared?.reviewingBy)
        XCTAssertEqual(shared?.reviewingStatus?.prURL, "https://github.com/acme/app/pull/2")
    }

    func testEveryOpenRowSelectsTheStatus() async throws {
        let selection = GitHubCodeBackend.reviewingStatusSelection
        XCTAssertEqual(
            GitHubCodeBackend.monitoredReviewSearchesQuery.components(separatedBy: selection).count - 1, 2)
        XCTAssertTrue(GitHubCodeBackend.monitoredViewerPRsQuery.contains("head: \(selection)"))
        let fake = FakeShellRunner()
        _ = try? await GitHubCodeBackend(shellRunner: fake)
            .prStates(refs: [PRRef(owner: "acme", repo: "app", number: 1)], viewerLogin: nil)
        XCTAssertTrue(fake.calls.first?.args.contains { $0.contains("head: \(selection)") } ?? false)
    }

    // MARK: The label older builds write

    func testRemovingTheLabelRunsFromTmpdir() async throws {
        let fake = FakeShellRunner()
        let url = "https://github.com/acme/app/pull/9"
        try await GitHubCodeBackend(shellRunner: fake).removeReviewingLabel(prURL: url)
        XCTAssertEqual(fake.calls[0].args, ["gh", "pr", "edit", url, "--remove-label", "crow:reviewing"])
        XCTAssertEqual(fake.calls[0].cwd, NSTemporaryDirectory())
    }

    func testReviewingByOnAMonitoredPRRequiresTheLabel() {
        let withLabel: [String: Any] = [
            "number": 1,
            "url": "https://github.com/acme/app/pull/1",
            "state": "OPEN",
            "labels": ["nodes": [["name": "crow:reviewing", "color": "FBCA04"]]],
            "timelineItems": ["nodes": [[
                "createdAt": "2026-09-01T00:00:00Z",
                "actor": ["login": "ada"],
                "label": ["name": "crow:reviewing"],
            ]]],
        ]
        XCTAssertEqual(GitHubCodeBackend.parsePRNode(withLabel)?.reviewingBy, "ada")

        var without = withLabel
        without["labels"] = ["nodes": [["name": "bug"]]]
        XCTAssertNil(GitHubCodeBackend.parsePRNode(without)?.reviewingBy)
    }

    func testParseOpenReviewingLabelsKeepsEachPRsLatestActor() throws {
        let json = """
        {"data":{
          "viewer":{"login":"ada"},
          "search":{"nodes":[
            {"url":"https://github.com/acme/app/pull/2","timelineItems":{"nodes":[
              {"createdAt":"2026-09-01T00:00:00Z","actor":{"login":"ada"},"label":{"name":"crow:reviewing"}}
            ]}},
            {"url":"https://github.com/acme/app/pull/3","labels":{"nodes":[{"name":"ci:full"}]},"timelineItems":{"nodes":[
              {"createdAt":"2026-09-04T00:00:00Z","actor":{"login":"bob"},"label":{"name":"crow:reviewing"}}
            ]}}
          ]}
        }}
        """
        let listing = try GitHubCodeBackend.parseOpenReviewingLabels(json)
        XCTAssertEqual(listing.viewerLogin, "ada")
        XCTAssertEqual(listing.candidates.map(\.url), [
            "https://github.com/acme/app/pull/2",
            "https://github.com/acme/app/pull/3",
        ])
        XCTAssertEqual(listing.candidates.map(\.latestActor), ["ada", "bob"])
        XCTAssertEqual(listing.candidates.map(\.hasFullSuiteLabel), [false, true])
    }
}
