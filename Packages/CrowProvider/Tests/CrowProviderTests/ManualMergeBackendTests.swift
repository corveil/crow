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
        "statusCheckRollup":{"state":"SUCCESS"}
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
