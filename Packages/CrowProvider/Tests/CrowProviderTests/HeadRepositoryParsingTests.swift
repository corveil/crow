import Foundation
import Testing
import CrowCore
@testable import CrowProvider

/// #1590: auto-rebase needs to know where a PR's head branch lives. A PR opened
/// from a fork has its head in another repository, and fetching it from
/// `origin` can never succeed.
@Suite("PR head repository parsing (#1590)")
struct HeadRepositoryParsingTests {

    private func monitoredPRsJSON(head: String) -> String {
        """
        {
          "data": {
            "viewerPRs": {
              "pullRequests": {
                "nodes": [
                  {
                    "number": 56607,
                    "url": "https://github.com/BerriAI/litellm/pull/56607",
                    "state": "OPEN",
                    "mergeable": "MERGEABLE",
                    "mergeStateStatus": "BLOCKED",
                    "headRefName": "feature/litellm-5763-corveil-logging",
                    "headRefOid": "abc",
                    "baseRefName": "main",
                    \(head)
                    "repository": {"nameWithOwner": "BerriAI/litellm"},
                    "labels": {"nodes": []},
                    "latestReviews": {"nodes": []},
                    "commits": {"nodes": []}
                  }
                ]
              }
            },
            "reviewPRs": {"nodes": []},
            "viewer": {"login": "someone"}
          }
        }
        """
    }

    @Test func readsAForkPRsHeadRepository() throws {
        let listing = try GitHubCodeBackend.parseMonitoredPRsResponse(monitoredPRsJSON(head: """
            "isCrossRepository": true,
            "headRepository": {"nameWithOwner": "dgershman/litellm", "url": "https://github.com/dgershman/litellm"},
            """))
        let pr = try #require(listing.viewerPRs.first)
        #expect(pr.isCrossRepository)
        #expect(pr.headRepoNameWithOwner == "dgershman/litellm")
        #expect(pr.headRepoURL == "https://github.com/dgershman/litellm")
    }

    @Test func aDeletedForkIsCrossRepoWithNoHeadRepository() throws {
        let listing = try GitHubCodeBackend.parseMonitoredPRsResponse(monitoredPRsJSON(head: """
            "isCrossRepository": true,
            "headRepository": null,
            """))
        let pr = try #require(listing.viewerPRs.first)
        #expect(pr.isCrossRepository)
        #expect(pr.headRepoURL.isEmpty)
    }

    @Test func absentFieldsReadAsSameRepo() throws {
        let listing = try GitHubCodeBackend.parseMonitoredPRsResponse(monitoredPRsJSON(head: ""))
        let pr = try #require(listing.viewerPRs.first)
        #expect(!pr.isCrossRepository)
        #expect(pr.headRepoNameWithOwner.isEmpty)
    }

    @Test func theStalePRPathCarriesTheHeadRepositoryToo() throws {
        let ref = PRRef(owner: "BerriAI", repo: "litellm", number: 56607)
        let json = """
        {"data":{"pr0":{"pullRequest":{
          "number":56607,"url":"https://github.com/BerriAI/litellm/pull/56607","state":"OPEN",
          "mergeable":"MERGEABLE","mergeStateStatus":"BLOCKED",
          "headRefName":"feat","headRefOid":"abc","baseRefName":"main",
          "isCrossRepository":true,
          "headRepository":{"nameWithOwner":"dgershman/litellm","url":"https://github.com/dgershman/litellm"},
          "repository":{"nameWithOwner":"BerriAI/litellm"}
        }}}}
        """
        let rec = try #require(GitHubCodeBackend.parseStalePRResponse(json, refs: [ref])[ref])
        #expect(rec.isCrossRepository)
        #expect(rec.headRepoURL == "https://github.com/dgershman/litellm")
    }

    @Test func theViewerQuerySelectsTheFields() {
        // Both PR paths that reach auto-rebase must select them; the stale
        // query is assembled inline, so its parse is covered above.
        #expect(GitHubCodeBackend.monitoredViewerPRsQuery.contains("isCrossRepository"))
        #expect(GitHubCodeBackend.monitoredViewerPRsQuery.contains("headRepository { nameWithOwner url }"))
    }

    @Test func aGitLabMRFromAnotherProjectIsCrossRepo() throws {
        let fork = GitLabCodeBackend.parseStaleMRResponse(
            #"{"iid": 3, "state": "opened", "source_branch": "f", "target_branch": "main", "source_project_id": 11, "target_project_id": 22}"#,
            fallbackURL: "https://gitlab.com/g/p/-/merge_requests/3", fallbackSlug: "g/p")
        #expect(fork?.isCrossRepository == true)
        // GitLab names the source project only by id, so there is no URL.
        #expect(fork?.headRepoURL == "")

        let same = GitLabCodeBackend.parseStaleMRResponse(
            #"{"iid": 3, "state": "opened", "source_project_id": 22, "target_project_id": 22}"#,
            fallbackURL: "x", fallbackSlug: "g/p")
        #expect(same?.isCrossRepository == false)
    }
}
