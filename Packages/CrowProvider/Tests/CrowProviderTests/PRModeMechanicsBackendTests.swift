import XCTest
import CrowCore
@testable import CrowProvider

/// crow#1817: what session merge modes need from GitHub. The merge snapshot
/// reads the merge gate's merge-without-review facts, and four small writes
/// do what leaving Ship needs: take `crow:merge` off, turn off armed
/// auto-merge, turn the PR back into a draft, and retitle it.
final class PRModeMechanicsBackendTests: XCTestCase {
    static let snapshotJSON = """
    {"data":{"repository":{
      "squashMergeAllowed":true,"mergeCommitAllowed":false,"rebaseMergeAllowed":false,
      "autoMergeAllowed":false,"nameWithOwner":"Acme/App",
      "pullRequest":{
        "number":7,"url":"https://github.com/acme/app/pull/7","title":"Add the thing","state":"OPEN",
        "isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","reviewDecision":"",
        "headRefName":"feature/x","headRefOid":"abc1234def5678",
        "labels":{"nodes":[{"name":"crow:merge"},{"name":"docs"}]},
        "statusCheckRollup":{"state":"SUCCESS","contexts":{"nodes":[
          {"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-12-08T17:35:10Z"},
          {"__typename":"StatusContext","context":"crow/review","state":"SUCCESS","createdAt":"2026-12-08T17:40:00Z"}
        ]}},
        "latestReviews":{"nodes":[{"state":"CHANGES_REQUESTED"},{"state":"COMMENTED"}]},
        "reviewAuthors":{"nodes":[
          {"state":"CHANGES_REQUESTED","author":{"login":"alice"}},
          {"state":"CHANGES_REQUESTED","author":{"login":"alice"}},
          {"state":"COMMENTED","author":{"login":"bob"}}
        ]},
        "reviewRequests":{"totalCount":1,"nodes":[
          {"requestedReviewer":{"__typename":"User","login":"alice"}}
        ]}
      }
    }}}
    """

    func testTheSnapshotReadsTheMergeGatesFacts() throws {
        let snap = try GitHubCodeBackend.parseMergeSnapshot(Self.snapshotJSON)
        XCTAssertEqual(snap.title, "Add the thing")
        XCTAssertEqual(snap.repoNameWithOwner, "Acme/App")
        XCTAssertEqual(snap.labels, ["crow:merge", "docs"])
        XCTAssertEqual(snap.changesRequestedReviewerLogins, ["alice"], "deduped")
        XCTAssertEqual(snap.pendingReviewerLogins, ["alice"])
        XCTAssertTrue(snap.hasPendingReviewRequest)
        XCTAssertTrue(snap.reviewsFetched)
        XCTAssertEqual(snap.selfReviewState, .passing)
        XCTAssertEqual(snap.repoAutoMergeAllowed, false)
    }

    func testAnOlderShapedResponseReadsAsNotFetched() throws {
        // No latestReviews / reviewRequests connections: empty lists mean
        // "not read", so the gate's merge-without-review path refuses.
        let snap = try GitHubCodeBackend.parseMergeSnapshot(ManualMergeBackendTests.snapshotJSON)
        XCTAssertFalse(snap.reviewsFetched)
        XCTAssertEqual(snap.selfReviewState, .missing)
        XCTAssertNil(snap.repoAutoMergeAllowed)
        XCTAssertEqual(snap.labels, [])
    }

    func testTheQueryAsksForThem() {
        let query = GitHubCodeBackend.mergeSnapshotQuery
        for field in ["autoMergeAllowed", "nameWithOwner", "title", "labels(first: 50)", "reviewRequests(",
                      "reviewAuthors: latestReviews(first: 20) { nodes { author { login } state commit { oid } } }"] {
            XCTAssertTrue(query.contains(field), field)
        }
    }

    func testTheWritesAreDirectArgvFromTmpdir() async throws {
        let fake = FakeShellRunner()
        let backend = GitHubCodeBackend(shellRunner: fake)
        let url = "https://github.com/acme/app/pull/7"
        try await backend.removeLabel(prURL: url, name: "crow:merge")
        try await backend.disableAutoMerge(prURL: url)
        try await backend.convertToDraft(prURL: url)
        try await backend.setPRTitle(prURL: url, title: "-WIP: odd")
        XCTAssertEqual(fake.calls.map(\.args), [
            ["gh", "pr", "edit", url, "--remove-label", "crow:merge"],
            ["gh", "pr", "merge", url, "--disable-auto"],
            ["gh", "pr", "ready", url, "--undo"],
            ["gh", "pr", "edit", url, "--title=-WIP: odd"],
        ])
        XCTAssertTrue(fake.calls.allSatisfy { $0.cwd == NSTemporaryDirectory() })
    }

    func testRemovingALabelThePRDoesNotHaveIsFine() async throws {
        let fake = FakeShellRunner()
        fake.responses = [.failure(ShellRunnerError.nonZeroExit(exitCode: 1, output: "'crow:merge' not found"))]
        try await GitHubCodeBackend(shellRunner: fake).removeLabel(
            prURL: "https://github.com/acme/app/pull/7", name: "crow:merge")
    }

    // MARK: ci:full (crow#1983)

    func testCIFullIsAddedWithOneCallWhereTheRepoHasTheLabel() async throws {
        let url = "https://github.com/acme/app/pull/7"
        let fake = FakeShellRunner()
        try await GitHubCodeBackend(shellRunner: fake).addFullSuiteLabel(prURL: url)
        XCTAssertEqual(fake.calls.map(\.args), [["gh", "pr", "edit", url, "--add-label", "ci:full"]])
    }

    func testCIFullIsCreatedInThePRsRepoWhenItIsMissingThere() async throws {
        let url = "https://github.com/acme/app/pull/7"
        let missing = ShellRunnerError.nonZeroExit(exitCode: 1, output: "failed to update \(url): 'ci:full' not found")
        let exists = ShellRunnerError.nonZeroExit(exitCode: 1, output: "label with name \"ci:full\" already exists")
        for created in [Result<String, Error>.success(""), .failure(exists)] {
            let fake = FakeShellRunner()
            fake.responses = [.failure(missing), created, .success("")]
            try await GitHubCodeBackend(shellRunner: fake).addFullSuiteLabel(prURL: url)
            XCTAssertEqual(fake.calls.map { Array($0.args.prefix(4)) }, [
                ["gh", "pr", "edit", url], ["gh", "label", "create", "ci:full"], ["gh", "pr", "edit", url],
            ])
            XCTAssertTrue(fake.calls[1].args.contains("github.com/acme/app"))
        }
    }

    func testAnyOtherFailureToAddCIFullThrowsAndCreatesNothing() async {
        let fake = FakeShellRunner()
        fake.responses = [.failure(ShellRunnerError.nonZeroExit(exitCode: 1, output: "HTTP 404: Not Found"))]
        do {
            try await GitHubCodeBackend(shellRunner: fake).addFullSuiteLabel(prURL: "https://github.com/acme/app/pull/7")
            XCTFail("reported as added")
        } catch {}
        XCTAssertEqual(fake.calls.count, 1)
    }

    /// Only gh's missing-label error passes: a PR or repo gh can't resolve
    /// also says "not found", and a disarm against it must report failure.
    func testAnyOtherNotFoundStillThrows() async {
        for output in [
            "GraphQL: Could not resolve to a PullRequest with the number of 7. (repository.pullRequest)",
            "GraphQL: Could not resolve to a Repository with the name 'acme/app'. (repository)",
            "HTTP 404: Not Found (https://api.github.com/repos/acme/app)",
            "'needs-triage' not found",
        ] {
            let fake = FakeShellRunner()
            fake.responses = [.failure(ShellRunnerError.nonZeroExit(exitCode: 1, output: output))]
            do {
                try await GitHubCodeBackend(shellRunner: fake).removeLabel(
                    prURL: "https://github.com/acme/app/pull/7", name: "crow:merge")
                XCTFail("treated as removed: \(output)")
            } catch {}
        }
    }

    /// gh fails when nothing is armed. The PR reads as off, so that is success.
    func testTurningOffAutoMergeThatIsAlreadyOffIsFine() async throws {
        let url = "https://github.com/acme/app/pull/7"
        let fake = FakeShellRunner()
        fake.responses = [
            .failure(ShellRunnerError.nonZeroExit(
                exitCode: 1, output: "GraphQL: Can't disable auto-merge for this pull request (disablePullRequestAutoMerge)")),
            .success("true\n"),
        ]
        try await GitHubCodeBackend(shellRunner: fake).disableAutoMerge(prURL: url)
        XCTAssertEqual(fake.calls.map(\.args), [
            ["gh", "pr", "merge", url, "--disable-auto"],
            ["gh", "pr", "view", url, "--json", "autoMergeRequest", "--jq", ".autoMergeRequest == null"],
        ])
    }

    /// Still armed, or not readable: the first error is the one reported.
    func testAFailureThatLeavesItArmedStillThrows() async {
        let refused = ShellRunnerError.nonZeroExit(exitCode: 1, output: "refused")
        let reads: [Result<String, Error>] = [
            .success("false\n"), .success(""),
            .failure(ShellRunnerError.nonZeroExit(exitCode: 1, output: "read failed")),
        ]
        for read in reads {
            let fake = FakeShellRunner()
            fake.responses = [.failure(refused), read]
            do {
                try await GitHubCodeBackend(shellRunner: fake).disableAutoMerge(
                    prURL: "https://github.com/acme/app/pull/7")
                XCTFail("treated as turned off")
            } catch ShellRunnerError.nonZeroExit(_, let output) {
                XCTAssertEqual(output, "refused")
            } catch { XCTFail("\(error)") }
        }
    }

    func testGitHubDeclaresTheMechanicsAndGitLabDoesNot() async {
        XCTAssertTrue(GitHubCodeBackend.declaredCapabilities.contains(.prModeMechanics))
        let gitlab = GitLabCodeBackend(shellRunner: FakeShellRunner(), host: nil)
        XCTAssertFalse(gitlab.capabilities.contains(.prModeMechanics))
        do {
            try await gitlab.convertToDraft(prURL: "https://gitlab.com/a/b/-/merge_requests/1")
            XCTFail("GitLab has no draft mechanics yet")
        } catch {}
    }
}
