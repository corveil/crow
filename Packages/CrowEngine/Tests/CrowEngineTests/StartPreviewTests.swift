import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// What New says a link is (crow#1988), from fixtures: no `gh`, no disk.
@Suite("Start preview (crow#1988)")
struct StartPreviewTests {
    static let issue = "https://github.com/acme/api/issues/45"
    static let pr = "https://github.com/acme/api/pull/7"

    static var config: AppConfig {
        var config = AppConfig(workspaces: [WorkspaceInfo(name: "Acme", alwaysInclude: ["acme/*"])])
        config.defaults.managerWorkspace = "Acme"
        return config
    }

    private func preview(
        _ url: String, item: Result<StartPreview.Item, StartWorkIOError> = .success(.init(title: "Fix login", author: "pat", state: "open")),
        login: String? = "me", cloned: Bool = true, config: AppConfig = StartPreviewTests.config,
        sessions: [Session] = [], links: [UUID: [SessionLink]] = [:]
    ) async -> StartPreview.Answer {
        let clone = StartWorkClone(
            name: "api", path: "/dev/Acme/api", remote: StartWorkRemote(host: "github.com", slug: "acme/api"))
        let io = StartPreview.IO(
            item: { _ in item }, login: { login }, listClones: { $0 == "/dev/Acme" && cloned ? [clone] : [] })
        return await StartPreview(devRoot: "/dev", config: config, io: io).run(url: url, sessions: sessions, links: links)
    }

    @Test func anIssueNamesItsTitleAndWorkspace() async {
        let answer = await preview(Self.issue + "#issuecomment-1")
        #expect(answer.kind == .issue)
        #expect(answer.url == Self.issue)
        #expect(answer.repo == "acme/api")
        #expect(answer.number == 45)
        #expect(answer.title == "Fix login")
        #expect(answer.workspace == "Acme")
        #expect(!answer.clones)
        #expect(answer.mine == nil)
        #expect(answer.problem == nil)
        #expect(answer.json["session"] == .null)
    }

    @Test func aRepoWithNoCloneSaysOneIsMade() async {
        let answer = await preview(Self.issue, cloned: false)
        #expect(answer.workspace == "Acme")
        #expect(answer.clones)
    }

    @Test func theSessionThatHasTheIssueIsFound() async {
        var live = Session(name: "api-45", kind: .work)
        live.ticketURL = "https://github.com/Acme/API/issues/45/"
        var done = live
        done = Session(name: "old", status: .completed, kind: .work)
        done.ticketURL = Self.issue
        #expect(await preview(Self.issue, sessions: [done]).holder == nil)
        #expect(await preview(Self.issue, sessions: [done, live]).holder?.id == live.id)
    }

    @Test func aPullRequestSaysWhoseItIs() async {
        let theirs = await preview(Self.pr + "/files")
        #expect(theirs.kind == .pullRequest)
        #expect(theirs.url == Self.pr)
        #expect(theirs.mine == false)
        #expect(await preview(Self.pr, login: "PAT").mine == true)
        #expect(await preview(Self.pr, login: nil).mine == nil)
    }

    @Test func aPullRequestTheTrackerCantReadIsNotCalledAnyones() async {
        let answer = await preview(Self.pr, item: .failure(StartWorkIOError("HTTP 404")))
        #expect(answer.mine == nil)
        #expect(answer.title == nil)
        #expect(answer.problem?.contains("HTTP 404") == true)
    }

    @Test func anIssueLinkToAPullRequestSaysSo() async {
        let answer = await preview(Self.issue, item: .success(.init(title: "x", isPullRequest: true)))
        #expect(answer.kind == .unsupported)
        #expect(answer.problem?.contains("is a pull request") == true)
    }

    /// New sends a bare Jira key's start by this address, and holds Start
    /// when there is none.
    @Test func aJiraKeyGetsItsAddress() async {
        let jira = WorkspaceInfo(name: "Acme", taskProvider: "jira", jiraProjectKey: "OPS", jiraSite: "acme.atlassian.net")
        let answer = await preview("OPS-9", config: AppConfig(workspaces: [jira]))
        #expect(answer.kind == .issue)
        #expect(answer.url == "https://acme.atlassian.net/browse/OPS-9")
        let unknown = await preview("OPS-9", config: AppConfig(workspaces: []))
        #expect(!unknown.url.hasPrefix("http"))
        #expect(unknown.problem?.isEmpty == false)
    }

    @Test func anotherPageIsUnsupported() async {
        for url in ["https://github.com/acme/api", "https://example.com", "nonsense"] {
            let answer = await preview(url)
            #expect(answer.kind == .unsupported, "\(url)")
            #expect(answer.problem?.isEmpty == false)
        }
    }

    // MARK: - Options

    @Test func anAgentsRowSaysWhereItRunsAndWhatItTakes() throws {
        var config = Self.config
        config.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk])
        let row = try #require(StartOptions.row(
            .claudeCode, name: "Claude Code", available: true, config: config, host: nil, catalog: nil).objectValue)
        #expect(row["work_runtime"] == .string("sdk"))
        #expect(row["sdk_problem"] == .null)
        // No runner has reported yet: the names Claude Code always takes.
        let models = try #require(row["models"]?.arrayValue).compactMap(\.objectValue)
        #expect(models.compactMap { $0["value"]?.stringValue } == ["opus", "sonnet", "haiku"])
        #expect(models.first?["supports_auto_mode"] == .bool(true))
        #expect(row["permission_modes"]?.arrayValue?.compactMap { $0.objectValue?["value"]?.stringValue }.first == "plan")

        let reported = AgentRuntimeCatalog(models: [AgentModelInfo(value: "m", displayName: "M")])
        let known = try #require(StartOptions.row(
            .claudeCode, name: "Claude Code", available: true, config: config, host: nil, catalog: reported).objectValue)
        #expect(known["models"]?.arrayValue?.count == 1)
    }

    @Test func theSDKRuntimeOffIsAProblemForASessionWithNoTicket() throws {
        var config = Self.config
        config.sdkRuntime = SDKRuntimeSettings(enabled: false)
        let row = try #require(StartOptions.row(
            .claudeCode, name: "Claude Code", available: true, config: config, host: nil, catalog: nil).objectValue)
        #expect(row["work_runtime"] == .string("terminal"))
        #expect(row["sdk_problem"]?.stringValue?.isEmpty == false)
    }
}
