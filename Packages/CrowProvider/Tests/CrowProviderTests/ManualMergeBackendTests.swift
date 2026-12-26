import XCTest
import CrowCore
@testable import CrowProvider

/// CROW-1598: the GitHub half of the operator's direct **Merge PR** — one
/// fresh GraphQL read of the merge gates and allowed methods, and a merge
/// pinned to a head with `--match-head-commit`, never `--admin`.
final class ManualMergeBackendTests: XCTestCase {
    static let snapshotJSON = """
    {"data":{"repository":{
      "squashMergeAllowed":false,"mergeCommitAllowed":true,"rebaseMergeAllowed":true,
      "pullRequest":{
        "number":7,"url":"https://github.com/acme/app/pull/7","state":"OPEN","isDraft":false,
        "mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","reviewDecision":"APPROVED",
        "headRefName":"feature/x","headRefOid":"abc1234def5678",
        "statusCheckRollup":{"state":"SUCCESS"},
        "latestReviews":{"nodes":[{"state":"COMMENTED"},{"state":"APPROVED"}]}
      }
    }}}
    """

    func testParseMergeSnapshotReadsGatesHeadAndAllowedMethods() throws {
        let snap = try GitHubCodeBackend.parseMergeSnapshot(Self.snapshotJSON)
        XCTAssertEqual(snap.number, 7)
        XCTAssertEqual(snap.state, "OPEN")
        XCTAssertFalse(snap.isDraft)
        XCTAssertEqual(snap.mergeable, "MERGEABLE")
        XCTAssertEqual(snap.mergeStateStatus, "CLEAN")
        XCTAssertEqual(snap.reviewDecision, "APPROVED")
        XCTAssertEqual(snap.checksState, "SUCCESS")
        XCTAssertEqual(snap.headRefOid, "abc1234def5678")
        XCTAssertEqual(snap.headRefName, "feature/x")
        XCTAssertEqual(snap.allowedMergeMethods, [.merge, .rebase])
        XCTAssertEqual(snap.latestReviewStates, ["COMMENTED", "APPROVED"])
    }

    /// CROW-1675: a superseded `CI Gate` red keeps the PR-level rollup at
    /// FAILURE. The snapshot counts the latest run of each check, as GitHub's
    /// branch protection does, so it doesn't refuse a merge GitHub would take.
    func testParseMergeSnapshotIgnoresSupersededReds() throws {
        let json = """
        {"data":{"repository":{"squashMergeAllowed":true,
          "pullRequest":{"number":1,"state":"OPEN","statusCheckRollup":{"state":"FAILURE","contexts":{"nodes":[
            {"__typename":"CheckRun","name":"CI Gate","conclusion":"FAILURE","status":"COMPLETED","startedAt":"2026-12-08T17:35:10Z"},
            {"__typename":"CheckRun","name":"CI Gate","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-12-08T17:56:01Z"},
            {"__typename":"CheckRun","name":"Lint","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-12-08T17:40:05Z"}
          ]}}}}}}
        """
        XCTAssertEqual(try GitHubCodeBackend.parseMergeSnapshot(json).checksState, "SUCCESS")

        let stillRed = json.replacingOccurrences(
            of: #""conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-12-08T17:56:01Z""#,
            with: #""conclusion":"FAILURE","status":"COMPLETED","startedAt":"2026-12-08T17:56:01Z""#)
        XCTAssertEqual(try GitHubCodeBackend.parseMergeSnapshot(stillRed).checksState, "FAILURE")
    }

    func testMergeSnapshotQuerySelectsRollupContexts() {
        let query = GitHubCodeBackend.mergeSnapshotQuery
        XCTAssertTrue(query.contains("contexts(first: 100)"))
        XCTAssertTrue(query.contains("startedAt completedAt"))
        XCTAssertTrue(query.contains("... on StatusContext { context state createdAt }"))
    }

    func testMergeSnapshotQueryReadsLatestReviews() {
        XCTAssertTrue(GitHubCodeBackend.mergeSnapshotQuery.contains("latestReviews(first: 20) { nodes { state } }"))
    }

    /// crow#1817 review round 4: the commit each approval was given on, so a
    /// full-send merge counts only an approval of the head. Other states and
    /// nodes without a commit add nothing.
    func testParseMergeSnapshotReadsTheCommitEachApprovalWasGivenOn() throws {
        let json = """
        {"data":{"repository":{"squashMergeAllowed":true,
          "pullRequest":{"number":7,"state":"OPEN","headRefOid":"def5678def5678",
            "latestReviews":{"nodes":[{"state":"APPROVED"},{"state":"CHANGES_REQUESTED"}]},
            "reviewAuthors":{"nodes":[
              {"author":{"login":"ada"},"state":"APPROVED","commit":{"oid":"abc1234abc1234"}},
              {"author":{"login":"bob"},"state":"CHANGES_REQUESTED","commit":{"oid":"def5678def5678"}},
              {"author":{"login":"cy"},"state":"APPROVED","commit":null}
            ]}}}}}
        """
        XCTAssertEqual(try GitHubCodeBackend.parseMergeSnapshot(json).approvedCommitOids, ["abc1234abc1234"])
        XCTAssertTrue(GitHubCodeBackend.mergeSnapshotQuery.contains(
            "reviewAuthors: latestReviews(first: 20) { nodes { author { login } state commit { oid } } }"))
    }

    func testTheViewerQueryReadsTheCommitEachReviewWasGivenOn() {
        XCTAssertTrue(GitHubCodeBackend.monitoredViewerPRsQuery.contains(
            "latestReviews(first: 20) { nodes { author { __typename login } state submittedAt commit { oid } } }"))
        let node: [String: Any] = [
            "number": 1, "url": "https://github.com/a/b/pull/1", "state": "OPEN", "headRefOid": "def5678",
            "repository": ["nameWithOwner": "a/b"],
            "latestReviews": ["nodes": [
                ["author": ["login": "ada"], "state": "APPROVED", "commit": ["oid": "abc1234"]],
                ["author": ["login": "bob"], "state": "APPROVED", "commit": ["oid": "def5678"]],
                ["author": ["login": "cy"], "state": "COMMENTED", "commit": ["oid": "0000000"]],
                ["author": ["__typename": "Bot", "login": "approver-app"], "state": "APPROVED",
                 "commit": ["oid": "abc1234"]],
            ]],
        ]
        let record = GitHubCodeBackend.parsePRNode(node)
        XCTAssertEqual(record?.approvedCommitOids, ["abc1234", "def5678", "abc1234"])
        // Who to ask again when the approval goes stale: people, not Apps (crow#1973).
        XCTAssertEqual(record?.approvedReviewerLogins, ["ada", "bob"])
    }

    func testHeadMatchesFullOrAbbreviatedPrefixOnly() {
        let snap = PRMergeSnapshot(number: 7, url: "u", state: "OPEN", headRefOid: "abc1234def5678")
        XCTAssertTrue(snap.headMatches("abc1234def5678"))
        XCTAssertTrue(snap.headMatches("ABC1234"))
        XCTAssertFalse(snap.headMatches("abc123"), "under seven characters")
        XCTAssertFalse(snap.headMatches("abc1234def5679"))
        XCTAssertFalse(snap.headMatches("bc1234d"), "not a prefix")
        XCTAssertFalse(PRMergeSnapshot(number: 7, url: "u", state: "OPEN").headMatches("abc1234"), "no head")
    }

    func testParseMergeSnapshotWithNoRollupHasEmptyChecks() throws {
        let json = """
        {"data":{"repository":{"squashMergeAllowed":true,
          "pullRequest":{"number":1,"state":"OPEN","statusCheckRollup":null}}}}
        """
        let snap = try GitHubCodeBackend.parseMergeSnapshot(json)
        XCTAssertEqual(snap.checksState, "")
        XCTAssertEqual(snap.mergeable, "UNKNOWN")
        XCTAssertEqual(snap.allowedMergeMethods, [.squash])
        XCTAssertEqual(snap.latestReviewStates, [])
    }

    func testParseMergeSnapshotThrowsWithoutThePullRequest() {
        XCTAssertThrowsError(try GitHubCodeBackend.parseMergeSnapshot(#"{"data":{"repository":{"pullRequest":null}}}"#))
        XCTAssertThrowsError(try GitHubCodeBackend.parseMergeSnapshot("not json"))
    }

    func testFetchMergeSnapshotQueriesByOwnerRepoNumberFromTmpdir() async throws {
        let fake = FakeShellRunner()
        fake.responses = [.success(Self.snapshotJSON)]
        let backend = GitHubCodeBackend(shellRunner: fake)
        _ = try await backend.fetchMergeSnapshot(prURL: "https://github.com/acme/app/pull/7")
        let args = fake.calls[0].args
        XCTAssertEqual(Array(args.prefix(3)), ["gh", "api", "graphql"])
        XCTAssertTrue(args.contains("owner=acme"))
        XCTAssertTrue(args.contains("name=app"))
        XCTAssertTrue(args.contains("number=7"))
        XCTAssertEqual(fake.calls[0].cwd, NSTemporaryDirectory())
    }

    func testMergePinsTheHeadDeletesTheBranchAndNeverUsesAdmin() async throws {
        let fake = FakeShellRunner()
        let backend = GitHubCodeBackend(shellRunner: fake)
        let url = "https://github.com/acme/app/pull/7"
        try await backend.merge(prURL: url, method: .rebase, matchHeadCommit: "abc1234def5678")
        XCTAssertEqual(fake.calls[0].args, [
            "gh", "pr", "merge", url, "--rebase", "--delete-branch", "--match-head-commit", "abc1234def5678",
        ])
        XCTAssertFalse(fake.calls[0].args.contains("--admin"))
        XCTAssertFalse(fake.calls[0].args.contains("--auto"))
        XCTAssertEqual(fake.calls[0].cwd, NSTemporaryDirectory())
    }

    func testMergeRefusesAMalformedHeadBeforeRunningGh() async {
        let fake = FakeShellRunner()
        let backend = GitHubCodeBackend(shellRunner: fake)
        for bad in ["--admin", "abc", "zzzzzzzz", ""] {
            do {
                try await backend.merge(prURL: "https://github.com/acme/app/pull/7", method: .squash, matchHeadCommit: bad)
                XCTFail("merged with head \(bad)")
            } catch {}
        }
        XCTAssertTrue(fake.calls.isEmpty)
    }

    func testPreferredMethodIsSquashThenMergeThenRebase() {
        XCTAssertEqual(PRMergeMethod.preferred(from: [.squash, .merge, .rebase]), .squash)
        XCTAssertEqual(PRMergeMethod.preferred(from: [.merge, .rebase]), .merge)
        XCTAssertEqual(PRMergeMethod.preferred(from: [.rebase]), .rebase)
        XCTAssertNil(PRMergeMethod.preferred(from: []))
    }

    func testDirectMergeCapabilityIsGitHubOnly() {
        XCTAssertTrue(ProviderManager.codeCapabilities(for: .github).contains(.directMerge))
        XCTAssertFalse(ProviderManager.codeCapabilities(for: .gitlab).contains(.directMerge))
        XCTAssertTrue(ProviderManager.codeCapabilities(for: .jira).isEmpty)
        XCTAssertEqual(GitHubCodeBackend(shellRunner: FakeShellRunner()).capabilities,
                       GitHubCodeBackend.declaredCapabilities)
    }

    func testGitLabInheritsTheThrowingDefaults() async {
        let backend = GitLabCodeBackend(shellRunner: FakeShellRunner(), host: nil)
        do {
            _ = try await backend.fetchMergeSnapshot(prURL: "https://gitlab.com/a/b/-/merge_requests/1")
            XCTFail("GitLab has no merge snapshot")
        } catch {}
        do {
            try await backend.merge(prURL: "https://gitlab.com/a/b/-/merge_requests/1", method: .squash, matchHeadCommit: "abc1234")
            XCTFail("GitLab has no direct merge")
        } catch {}
    }
}
