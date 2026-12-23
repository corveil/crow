import Foundation
import Testing
@testable import CrowEngine

/// The live PR lookup against canned `gh` / `glab` output (crow#1940).
@Suite("Start work: finding the ticket's PR (crow#1940)")
struct StartWorkPRSearchTests {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [[String]] = []
        func add(_ args: [String]) { lock.lock(); list.append(args); lock.unlock() }
        var all: [[String]] { lock.lock(); defer { lock.unlock() }; return list }
    }

    private let github = StartWorkCodeRepo(provider: .github, host: "github.com", slug: "acme/api")
    private let gitlab = StartWorkCodeRepo(provider: .gitlab, host: "gitlab.example.com", slug: "acme/web")
    private let githubTicket = StartWorkTicket(
        provider: .github, host: "github.com", namespace: "acme", repo: "api", number: 45,
        url: "https://github.com/acme/api/issues/45")
    private let gitlabTicket = StartWorkTicket(
        provider: .gitlab, host: "gitlab.example.com", namespace: "acme", repo: "web", number: 9,
        url: "https://gitlab.example.com/acme/web/-/issues/9")
    private let jiraTicket = StartWorkTicket(
        provider: .jira, host: "acme.atlassian.net", namespace: "MAXX", repo: "", number: 6859,
        jiraKey: "MAXX-6859", url: "https://acme.atlassian.net/browse/MAXX-6859")

    /// Run the lookup: `closers` answers the closing-link read, `hits` the search.
    private func find(
        _ code: StartWorkCodeRepo, _ ticket: StartWorkTicket, hits: String,
        closers: Result<String, StartWorkIOError> = .success("[]")
    ) async -> (result: Result<[StartWorkPR], StartWorkIOError>, calls: [[String]]) {
        let calls = Calls()
        let answer: @Sendable ([String]) -> Result<String, StartWorkIOError> = { args in
            calls.add(args)
            let asksClosers = args.contains("graphql") || args.contains { $0.contains("/closed_by") }
            return asksClosers ? closers : .success(hits)
        }
        let result = await StartWorkPRSearch.openPRs(
            code: code, ticket: ticket, gh: { answer($0) }, glab: { _, args in answer(args) })
        return (result, calls.all)
    }

    private func selected(_ result: Result<[StartWorkPR], StartWorkIOError>, _ ticket: StartWorkTicket) throws -> Int? {
        StartWork.selectPR(try result.get(), ticketToken: ticket.nameToken)?.number
    }

    private func githubHit(_ n: Int, _ head: String, fork: Bool = false) -> String {
        #"{"number":\#(n),"title":"t","headRefName":"\#(head)","url":"https://github.com/acme/api/pull/\#(n)","isCrossRepository":\#(fork)}"#
    }

    private func githubClosing(_ n: Int, _ head: String, repo: String = "acme/api", state: String = "OPEN") -> String {
        #"{"number":\#(n),"title":"t","headRefName":"\#(head)","url":"https://github.com/\#(repo)/pull/\#(n)","state":"\#(state)","isCrossRepository":false,"repository":{"nameWithOwner":"\#(repo)"}}"#
    }

    private func githubClosers(_ nodes: String...) -> Result<String, StartWorkIOError> {
        .success(#"{"data":{"repository":{"nameWithOwner":"Acme/api","issue":{"closedByPullRequestsReferences":{"nodes":[\#(nodes.joined(separator: ","))]}}}}}"#)
    }

    private func gitlabMR(_ n: Int, _ head: String, project: String = "acme/web", state: String = "opened", source: Int = 1) -> String {
        #"{"iid":\#(n),"title":"t","source_branch":"\#(head)","state":"\#(state)","source_project_id":\#(source),"target_project_id":1,"web_url":"https://gitlab.example.com/\#(project)/-/merge_requests/\#(n)"}"#
    }

    // MARK: GitHub

    @Test func githubMentionIsNotSelected() async throws {
        let found = await find(github, githubTicket, hits: "[\(githubHit(50, "feature/unrelated"))]", closers: githubClosers())
        #expect(try selected(found.result, githubTicket) == nil)
    }

    @Test func githubCloserIsSelectedOnlyFromTheTicketsRepo() async throws {
        let own = await find(github, githubTicket, hits: "[]", closers: githubClosers(githubClosing(46, "fix-tabs")))
        #expect(try selected(own.result, githubTicket) == 46)
        let query = own.calls.first { $0.contains("graphql") } ?? []
        #expect(query.contains("owner=acme") && query.contains("name=api") && query.contains("number=45"))

        let other = await find(
            github, githubTicket, hits: "[\(githubHit(46, "fix-tabs"))]",
            closers: githubClosers(githubClosing(46, "fix-tabs", repo: "acme/other"), githubClosing(47, "x", state: "MERGED")))
        #expect(try selected(other.result, githubTicket) == nil)
    }

    @Test func manyTextMatchesDoNotHideTheTicketsPR() async throws {
        let noise = (100..<140).map { githubHit($0, "feature/noise-\($0)") }
        let hits = "[\((noise + [githubHit(46, "feature/api-45-x")]).joined(separator: ","))]"
        let found = await find(github, githubTicket, hits: hits, closers: githubClosers())
        #expect(try selected(found.result, githubTicket) == 46)
        let list = try #require(found.calls.first { $0.contains("list") })
        let limit = try #require(list.firstIndex(of: "--limit"))
        #expect(list[limit + 1] == "1000")
    }

    @Test func aPRFoundBothWaysIsListedOnceAsClosing() async throws {
        let found = await find(
            github, githubTicket, hits: "[\(githubHit(46, "a")),\(githubHit(47, "b", fork: true))]",
            closers: githubClosers(githubClosing(46, "a")))
        let prs = try found.result.get()
        #expect(prs.map(\.number) == [46, 47])
        #expect(prs.map(\.closesTicket) == [true, false])
        #expect(prs.map(\.isFromFork) == [false, true])
    }

    @Test func anUnreadClosingLinkIsAnErrorNotANewBranch() async {
        let failed = await find(github, githubTicket, hits: "[]", closers: .failure(StartWorkIOError("rate limited")))
        #expect(failed.result == .failure(StartWorkIOError("rate limited")))
        let garbled = await find(github, githubTicket, hits: "[]", closers: .success(#"{"data":{"repository":null}}"#))
        #expect(garbled.result == .failure(StartWorkIOError("unreadable response")))
    }

    // MARK: GitLab

    @Test func gitlabFollowsTheSameRule() async throws {
        let mention = await find(gitlab, gitlabTicket, hits: "[\(gitlabMR(50, "unrelated"))]")
        #expect(try selected(mention.result, gitlabTicket) == nil)
        #expect(mention.calls.allSatisfy { $0.contains("--paginate") })
        #expect(mention.calls.contains { $0.contains("projects/acme%2Fweb/issues/9/closed_by?per_page=100") })

        let named = await find(gitlab, gitlabTicket, hits: "[\(gitlabMR(50, "unrelated"))][\(gitlabMR(51, "feature/web-9-x"))]")
        #expect(try selected(named.result, gitlabTicket) == 51)

        let closes = await find(gitlab, gitlabTicket, hits: "[]", closers: .success("[\(gitlabMR(52, "tabs"))]"))
        #expect(try selected(closes.result, gitlabTicket) == 52)

        let notOurs = await find(gitlab, gitlabTicket, hits: "[]", closers: .success(
            "[\(gitlabMR(53, "a", project: "acme/other")),\(gitlabMR(54, "b", state: "merged")),\(gitlabMR(55, "main", source: 2))]"))
        #expect(try selected(notOurs.result, gitlabTicket) == nil)
    }

    // MARK: Jira

    @Test func jiraGoesByTheKeyInTheBranch() async throws {
        let mention = await find(github, jiraTicket, hits: "[\(githubHit(50, "feature/unrelated-6859"))]")
        #expect(try selected(mention.result, jiraTicket) == nil)
        // No closing link to read: one call, the search for the key.
        #expect(mention.calls.count == 1)
        #expect(mention.calls.first?.contains("MAXX-6859") == true)

        let named = await find(github, jiraTicket, hits: "[\(githubHit(51, "feature/api-MAXX-6859-x"))]")
        #expect(try selected(named.result, jiraTicket) == 51)

        let onGitLab = await find(gitlab, jiraTicket, hits: "[\(gitlabMR(50, "x")),\(gitlabMR(51, "web-maxx-6859"))]")
        #expect(try selected(onGitLab.result, jiraTicket) == 51)
        #expect(onGitLab.calls.count == 1)
    }
}
