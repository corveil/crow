import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// Keeping the merge numbers (crow#1982): what is read from GitHub, what a
/// restart keeps, and what the RPCs hand out. GitHub is a fake, and every
/// repo and PR is invented.
@Suite("Merge numbers service (crow#1982)")
@MainActor
struct MergeNumbersServiceTests {
    final class FakeGitHub: @unchecked Sendable {
        private let lock = NSLock()
        private var _now = MergeNumbers.start(ofDay: "2026-03-20")!.addingTimeInterval(12 * 3_600)
        private var _prs: [String: [MergeNumbers.PR]] = [:]
        private var _runs: [String: [MergeNumbers.Run]] = [:]
        private var _failing = Set<String>()
        private var _reads: [String] = []
        private var _gated: [String] = []

        var now: Date { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
        var prs: [String: [MergeNumbers.PR]] { get { lock.withLock { _prs } } set { lock.withLock { _prs = newValue } } }
        var runs: [String: [MergeNumbers.Run]] { get { lock.withLock { _runs } } set { lock.withLock { _runs = newValue } } }
        var failing: Set<String> { get { lock.withLock { _failing } } set { lock.withLock { _failing = newValue } } }
        var gated: [String] { get { lock.withLock { _gated } } set { lock.withLock { _gated = newValue } } }
        /// `repo workflow day` of each read of the runs, and `repo gate`.
        var reads: [String] { get { lock.withLock { _reads } } set { lock.withLock { _reads = newValue } } }

        struct Offline: Error, CustomStringConvertible { let description = "offline" }

        func io() -> MergeNumbersService.IO {
            .init(
                prs: { repo, _, _ in
                    if self.failing.contains(repo) { throw Offline() }
                    return self.prs[repo] ?? []
                },
                runs: { repo, workflow, from, to in
                    self.reads.append("\(repo) \(workflow ?? "all") \(MergeNumbers.day(of: from))")
                    return (self.runs[repo] ?? []).filter {
                        $0.createdAt >= from && $0.createdAt <= to && (workflow == nil || $0.workflow == workflow)
                    }
                },
                gatedWorkflows: { repo in
                    self.reads.append("\(repo) gate")
                    return self.gated
                },
                now: { self.now })
        }

        /// A PR merged at `hour` of `day`, approved 10 minutes before, with
        /// `suites` runs and `updates` branch updates.
        func merge(_ repo: String, _ number: Int, day: String, hour: Double = 6, suites: Int = 1, updates: Int = 0,
                   wait: Double = 10) {
            let at = MergeNumbers.start(ofDay: day)!.addingTimeInterval(hour * 3_600)
            let created = at.addingTimeInterval(-3_600)
            var pr = MergeNumbers.PR(number: number, branch: "b\(number)", createdAt: created, mergedAt: at)
            pr.approvals = [at.addingTimeInterval(-wait * 60)]
            for i in 0..<updates {
                pr.pushes["u\(number)-\(i)"] = .init(at: created.addingTimeInterval(Double(i + 1) * 60), isBranchUpdate: true)
            }
            prs[repo, default: []].append(pr)
            for i in 0..<suites {
                runs[repo, default: []].append(.init(
                    id: number * 100 + i, workflow: ".github/workflows/ci.yml", branch: "b\(number)",
                    sha: "s\(number)-\(i)", createdAt: created.addingTimeInterval(Double(i) * 120)))
            }
        }
    }

    let gh = FakeGitHub()
    let appState = AppState()
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("merge-numbers-\(UUID().uuidString)").appendingPathComponent("merge-numbers.json")
    var config: AppConfig = {
        var config = AppConfig()
        try? ExperimentFlags.startTrial(.sessionAutonomy, now: Date(), in: &config)
        return config
    }()

    func service() -> MergeNumbersService {
        MergeNumbersService(appState: appState, url: url, io: gh.io(), configProvider: { [config] in config })
    }

    @discardableResult
    func session(_ repo: String, _ number: Int, autonomy: SessionAutonomy? = nil) -> UUID {
        let session = Session(name: "s\(number)", status: .active, kind: .work, autonomy: autonomy)
        appState.sessions.append(session)
        appState.links[session.id] = [SessionLink(
            sessionID: session.id, label: "PR #\(number)", url: "https://github.com/\(repo)/pull/\(number)", linkType: .pr)]
        return session.id
    }

    func row(_ service: MergeNumbersService, _ repo: String = "o/r") -> [String: JSONValue] {
        service.pipelineJSON(repo: repo).objectValue?["repos"]?.arrayValue?.first?.objectValue ?? [:]
    }

    func day(_ service: MergeNumbersService, _ day: String, repo: String = "o/r") -> [String: JSONValue] {
        row(service, repo)["days"]?.arrayValue?.compactMap(\.objectValue).first { $0["day"] == .string(day) } ?? [:]
    }

    // MARK: Reading

    @Test func thirtyDaysAreReadOnceAndOnlyTheOpenOnesAgain() async {
        session("O/R", 1)
        gh.merge("o/r", 1, day: "2026-03-18", suites: 3, updates: 2)
        let service = service()
        await service.refresh()
        #expect(gh.reads.count == 30)
        #expect(day(service, "2026-03-18")["suites_per_merged_pr"] == .double(3))
        #expect(day(service, "2026-03-18")["branch_updates_per_merge"] == .double(2))
        #expect(day(service, "2026-03-18")["approval_to_merge_minutes"] == .double(10))
        #expect(day(service, "2026-03-18")["complete"] == .bool(true))

        gh.reads = []
        gh.now += 900
        await service.refresh()
        #expect(gh.reads == ["o/r all 2026-03-20"])
    }

    @Test func aRestartKeepsTheDaysAndReadsOnlyWhatItMissed() async {
        session("o/r", 1)
        gh.merge("o/r", 1, day: "2026-03-18", suites: 2)
        await service().refresh()

        // Off for two days, and GitHub no longer lists the old PR.
        gh.now += 2 * 86_400
        gh.reads = []
        gh.prs = [:]
        gh.merge("o/r", 2, day: "2026-03-21", suites: 4)
        let after = service()
        #expect(day(after, "2026-03-18")["suites"] == .int(2), "there before the first read")
        await after.refresh()
        #expect(gh.reads == ["2026-03-20", "2026-03-21", "2026-03-22"].map { "o/r all \($0)" })
        #expect(day(after, "2026-03-18")["suites"] == .int(2))
        #expect(day(after, "2026-03-21")["suites"] == .int(4))
        #expect(row(after)["days"]?.arrayValue?.count == 30, "the oldest two left")
    }

    @Test func aDamagedFileIsCountedAgain() async throws {
        session("o/r", 1)
        gh.merge("o/r", 1, day: "2026-03-18", suites: 2)
        await service().refresh()
        try Data("{\"repos\": {".utf8).write(to: url)
        let after = service()
        #expect(row(after)["days"] == .array([]))
        await after.refresh()
        #expect(day(after, "2026-03-18")["suites"] == .int(2))
        #expect(day(service(), "2026-03-18")["suites"] == .int(2), "and saved")
    }

    @Test func aDayWithNoMergesHasNullsNotZeros() async {
        session("o/r", 1)
        let service = service()
        await service.refresh()
        let day = day(service, "2026-03-18")
        #expect(day["merged"] == .int(0))
        for key in ["suites_per_merged_pr", "branch_updates_per_merge", "approval_to_merge_minutes", "unasked_suites"] {
            #expect(day[key] == .null, "\(key)")
        }
        #expect(row(service)["recent"] == .null)
        #expect(row(service)["normal"]?.objectValue?["suites_per_merged_pr"] == .null)
        #expect(service.alertsJSON() == .array([]))
    }

    @Test func aFailedReadKeepsTheOldDaysAndSaysWhy() async {
        session("o/r", 1)
        session("o/s", 2)
        gh.merge("o/r", 1, day: "2026-03-18", suites: 2)
        let service = service()
        await service.refresh()
        gh.failing = ["o/r"]
        gh.now += 900
        await service.refresh()
        #expect(day(service, "2026-03-18")["suites"] == .int(2))
        #expect(row(service)["error"] == .string("offline"))
        #expect(row(service, "o/s")["error"] == .null, "one repo's failure isn't another's")
        gh.failing = []
        await service.refresh()
        #expect(row(service)["error"] == .null)
    }

    @Test func onlyTheGatedWorkflowIsReadWhereCIFullGatesIt() async {
        session("o/r", 1)
        gh.gated = ["test.yml"]
        gh.merge("o/r", 1, day: "2026-03-19")
        gh.prs["o/r"]?[0].labelEvents = [.init(
            at: MergeNumbers.start(ofDay: "2026-03-19")!.addingTimeInterval(5.5 * 3_600), name: "ci:full", added: true)]
        let start = MergeNumbers.start(ofDay: "2026-03-19")!
        gh.runs["o/r"] = [5.1, 5.6, 5.8].enumerated().map { i, hour in
            .init(id: i, workflow: "test.yml", branch: "b1", sha: "s\(i)", createdAt: start.addingTimeInterval(hour * 3_600))
        }
        let service = service()
        await service.refresh()
        #expect(gh.reads.first == "o/r gate")
        #expect(gh.reads.dropFirst().allSatisfy { $0.hasPrefix("o/r test.yml") })
        #expect(day(service, "2026-03-19")["suites"] == .int(2), "the first ran before the label")
        #expect(row(service)["label_gated"] == .bool(true))

        gh.reads = []
        gh.now += 900
        await service.refresh()
        #expect(gh.reads == ["o/r test.yml 2026-03-20"], "the gate isn't looked for again")
    }

    @Test func aRepoWithoutTheLabelIsNeverAskedForItsGate() async {
        session("o/r", 1)
        await service().refresh()
        #expect(!gh.reads.contains("o/r gate"))
    }

    @Test func readingWaitsWhileTheRateLimitIsLow() async {
        session("o/r", 1)
        let service = service()
        appState.githubRateLimit = GitHubRateLimit(
            remaining: 100, limit: 5_000, resetAt: gh.now.addingTimeInterval(600), cost: 1, observedAt: gh.now)
        await service.tick()
        #expect(gh.reads.isEmpty)
        gh.now += 601
        await service.tick()
        #expect(!gh.reads.isEmpty, "the limit reset")
        gh.reads = []
        gh.now += 60
        await service.tick()
        #expect(gh.reads.isEmpty, "every quarter of an hour")
    }

    @Test func onlyTheBusiestReposAreReadAndTheRestAreNamed() async {
        for i in 0..<12 { session("o/r\(i)", i + 1) }
        session("o/r11", 99)
        appState.links[session("x/y", 1)] = [SessionLink(
            sessionID: UUID(), label: "MR", url: "https://gitlab.com/x/y/-/merge_requests/1", linkType: .pr)]
        let service = service()
        await service.refresh()
        #expect(Set(gh.reads.map { $0.split(separator: " ")[0] }).count == 10)
        let json = service.pipelineJSON().objectValue
        #expect(json?["repos"]?.arrayValue?.first?.objectValue?["repo"] == .string("o/r11"))
        #expect(json?["not_read"]?.arrayValue?.count == 2)
    }

    // MARK: Held PRs

    @Test func aHeldPRsUnaskedSuiteAlertsAndSurvivesARestart() async {
        let id = session("o/r", 7, autonomy: .stop)
        let service = service()
        service.noteHeld()
        #expect(service.state.repos["o/r"]?.held.map(\.pr) == [7])

        // A branch update an hour later starts a suite on it.
        let update = gh.now.addingTimeInterval(3_600)
        var pr = MergeNumbers.PR(number: 7, branch: "b7", createdAt: gh.now.addingTimeInterval(-3_600))
        pr.pushes = ["u": .init(at: update, isBranchUpdate: true)]
        gh.prs["o/r"] = [pr]
        gh.runs["o/r"] = [.init(id: 1, workflow: "ci.yml", branch: "b7", sha: "u", createdAt: update)]
        gh.now += 2 * 3_600
        var changes = 0
        service.onAlertsChanged = { changes += 1 }
        await service.refresh()
        #expect(changes == 1)
        #expect(day(service, "2026-03-20")["unasked_suites"] == .double(1))
        #expect(day(service, "2026-03-19")["unasked_suites"] == .null, "held PRs weren't noted yet")
        let alerts = service.alertsJSON().arrayValue
        #expect(alerts?.count == 1)
        #expect(alerts?.first?.objectValue?["repo"] == .string("o/r"))
        #expect(self.service().alertsJSON() == service.alertsJSON(), "a restart keeps it, with its time")

        gh.now += 900
        await service.refresh()
        #expect(changes == 1, "the same alert isn't news")
        #expect(service.alertsJSON().arrayValue == alerts)

        // Released, and a day later it is gone.
        appState.sessions[appState.sessions.firstIndex { $0.id == id }!].autonomy = .send
        service.noteHeld()
        #expect(service.state.repos["o/r"]?.held.first?.to == gh.now)
        gh.now += 86_400
        await service.refresh()
        #expect(service.alertsJSON() == .array([]))
        #expect(changes == 2)
    }

    @Test func aRepoNumberWellAboveItsNormalAlertsOnceAndClears() async {
        session("o/r", 1)
        var number = 1
        for d in 6...18 {
            for _ in 0..<3 {
                gh.merge("o/r", number, day: String(format: "2026-03-%02d", d))
                number += 1
            }
        }
        let service = service()
        await service.refresh()
        #expect(service.alertsJSON() == .array([]))
        for hour in 1...6 {
            gh.merge("o/r", number, day: "2026-03-20", hour: Double(hour) + 1, suites: 4)
            number += 1
        }
        await service.refresh()
        let alert = service.alertsJSON().arrayValue?.first?.objectValue
        #expect(alert?["alerts"]?.arrayValue?.count == 1)
        #expect(alert?["alerts"]?.arrayValue?.first?.objectValue?["metric"] == .string("suites_per_merged_pr"))
        #expect(alert?["alerts"]?.arrayValue?.first?.objectValue?["normal"] == .double(1))
        let since = alert?["since"]

        gh.now += 86_400
        for hour in 1...6 {
            gh.merge("o/r", number, day: "2026-03-21", hour: Double(hour) + 1, suites: 4)
            number += 1
        }
        await service.refresh()
        #expect(service.alertsJSON().arrayValue?.first?.objectValue?["since"] == since, "the same one the next day")

        gh.now += 86_400
        for hour in 1...6 {
            gh.merge("o/r", number, day: "2026-03-22", hour: Double(hour) + 1)
            number += 1
        }
        await service.refresh()
        #expect(service.alertsJSON() == .array([]))
    }

    // MARK: GitHub's answers

    @Test func aTimelineBecomesLabelsPushesAndApprovals() throws {
        func commit(_ oid: String, _ subject: String, authored: String = "2026-03-01T00:00:00Z") -> String {
            #"{"oid":"\#(oid)","authoredDate":"\#(authored)","committedDate":"2026-03-10T01:00:00Z","#
                + #""messageHeadline":"\#(subject)","additions":3,"deletions":1}"#
        }
        let text = """
        {"data":{"search":{"pageInfo":{"hasNextPage":true,"endCursor":"c1"},"nodes":[{
          "number":5,"headRefName":"b5","isCrossRepository":false,"createdAt":"2026-03-10T00:00:00Z",
          "mergedAt":"2026-03-10T09:00:00Z","closedAt":"2026-03-10T09:00:00Z",
          "timelineItems":{"nodes":[
            {"__typename":"PullRequestCommit","commit":\(commit("m1", "Merge branch 'main' into b5"))},
            {"__typename":"HeadRefForcePushedEvent","createdAt":"2026-03-10T02:00:00Z",
             "beforeCommit":\(commit("w1", "Add prices")),"afterCommit":\(commit("w2", "Add prices"))},
            {"__typename":"HeadRefForcePushedEvent","createdAt":"2026-03-10T03:00:00Z",
             "beforeCommit":null,"afterCommit":\(commit("w3", "Add prices"))},
            {"__typename":"LabeledEvent","createdAt":"2026-03-10T04:00:00Z","lbl":{"name":"ci:full"}},
            {"__typename":"UnlabeledEvent","createdAt":"2026-03-10T03:30:00Z","lbl":null},
            {"__typename":"PullRequestReview","state":"COMMENTED","submittedAt":"2026-03-10T04:30:00Z"},
            {"__typename":"PullRequestReview","state":"APPROVED","submittedAt":"2026-03-10T05:00:00Z"}
          ]}},{}]}}}
        """
        let page = try MergeNumbersParse.prs(text)
        #expect(page.next == "c1")
        let pr = try #require(page.prs.first)
        #expect(page.prs.count == 1)
        #expect(pr.pushes.mapValues(\.isBranchUpdate) == ["m1": true, "w1": false, "w2": true, "w3": false])
        #expect(pr.labelEvents.map(\.name) == ["ci:full"])
        #expect(pr.approvals.count == 1)
        #expect(pr.usesFullSuiteLabel)
    }

    @Test func anErrorAnswerIsNotAnEmptyOne() {
        #expect(throws: (any Error).self) { try MergeNumbersParse.prs(#"{"errors":[{"message":"no"}]}"#) }
        #expect(throws: (any Error).self) { try MergeNumbersParse.runs("", repo: "o/r") }
    }

    @Test func ghIsAskedPageByPageAndTheGateIsReadFromARunThatEnded() async throws {
        final class Shell: ShellRunner, @unchecked Sendable {
            let lock = NSLock()
            var calls: [[String]] = []
            func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
                let page = lock.withLock { calls.append(args); return calls.count }
                if args.contains(where: { $0.hasSuffix("jobs?per_page=100") }) { return "Lint\nCI Gate\n" }
                let count = page == 1 ? 100 : 1
                let row = #"{"id":1,"path":".github/workflows/test.yml@refs/x","branch":"b","sha":"s","#
                    + #""at":"2026-03-10T00:00:00Z","from":"O/R"}"#
                return "[" + Array(repeating: row, count: count).joined(separator: ",") + "]"
            }
        }
        let shell = Shell()
        let io = MergeNumbersService.IO.live(shell: shell)
        let start = MergeNumbers.start(ofDay: "2026-03-10")!
        let runs = try await io.runs("o/r", ".github/workflows/test.yml", start, start.addingTimeInterval(86_399))
        #expect(runs.count == 101)
        #expect(runs.first?.workflow == ".github/workflows/test.yml")
        #expect(runs.first?.fromFork == false)
        #expect(shell.calls.first?.contains("repos/o/r/actions/workflows/test.yml/runs") == true)
        #expect(shell.calls.first?.contains("created=2026-03-10T00:00:00Z..2026-03-10T23:59:59Z") == true)

        #expect(try await io.gatedWorkflows("o/r") == [".github/workflows/test.yml"])
        let listing = shell.calls[2]
        #expect(listing.contains("status=completed"))
        #expect(listing.last?.contains(#"select(.conclusion == "success" or .conclusion == "failure")"#) == true)
        await #expect(throws: (any Error).self) { try await io.gatedWorkflows("o/r; rm") }
    }
}
