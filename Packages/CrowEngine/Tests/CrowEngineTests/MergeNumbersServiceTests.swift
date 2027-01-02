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
                prs: { repo, _ in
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

        /// A PR on Ship merged at `hour` of `day`, approved 10 minutes before, with
        /// `suites` runs and `updates` branch updates.
        func merge(_ repo: String, _ number: Int, day: String, hour: Double = 6, suites: Int = 1, updates: Int = 0,
                   wait: Double = 10) {
            let at = MergeNumbers.start(ofDay: day)!.addingTimeInterval(hour * 3_600)
            let created = at.addingTimeInterval(-3_600)
            var pr = MergeNumbers.PR(number: number, branch: "b\(number)", createdAt: created, mergedAt: at)
            pr.reviews = [.init(at: at.addingTimeInterval(-wait * 60), reviewer: "kim")]
            pr.labelEvents = [.init(at: created, name: "crow:merge", added: true)]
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
    var config = AppConfig()

    func service() -> MergeNumbersService {
        MergeNumbersService(appState: appState, url: url, io: gh.io(), configProvider: { [config] in config })
    }

    @discardableResult
    func session(_ repo: String, _ number: Int, setting: SessionAutonomy? = nil) -> UUID {
        let session = Session(name: "s\(number)", status: .active, kind: .work,
            mergeSetting: setting.map { .init(mode: $0, source: .set) })
        appState.sessions.append(session)
        appState.links[session.id] = [SessionLink(
            sessionID: session.id, label: "PR #\(number)", url: "https://github.com/\(repo)/pull/\(number)", linkType: .pr)]
        appState.prStatus[session.id] = PRStatus(checksPass: .passing, reviewStatus: .approved)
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
        #expect(day(service, "2026-03-18")["ship_to_merge_minutes"] == .double(10))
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
        for key in ["suites_per_merged_pr", "branch_updates_per_merge", "ship_to_merge_minutes", "person_wait_minutes", "unasked_suites"] {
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
        let id = session("o/r", 7, setting: .hold)
        let service = service()
        service.noteSettings()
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
        appState.sessions[appState.sessions.firstIndex { $0.id == id }!].mergeSetting = .init(mode: .ship, source: .set)
        service.noteSettings()
        #expect(service.state.repos["o/r"]?.held.first?.to == gh.now)
        gh.now += 86_400
        await service.refresh()
        #expect(service.alertsJSON() == .array([]))
        #expect(changes == 2)
    }

    @Test func aClosedPROrAFinishedSessionHoldsNothing() async {
        let merged = session("o/r", 7, setting: .hold)
        let done = session("o/r", 8, setting: .hold)
        let service = service()
        service.noteSettings()
        let closed = gh.now + 60
        gh.now = closed
        appState.prStatus[merged]?.isOpen = false
        appState.sessions[appState.sessions.firstIndex { $0.id == done }!].status = .completed
        service.noteSettings()
        #expect(service.state.repos["o/r"]?.held.map(\.to) == [closed, closed])
        gh.now += 2 * 86_400
        service.noteSettings()
        await service.refresh()
        #expect(day(service, "2026-03-20")["unasked_suites"] == .double(0))
        #expect(day(service, "2026-03-21")["unasked_suites"] == .null, "nothing was held, so not 0")
    }

    @Test func aPRThatClosedWhileCrowdWasOffWasHeldUntilThen() async {
        let id = session("o/r", 7, setting: .hold)
        service().noteSettings()

        // Back three days later. Until the board has read the PR, the span
        // stands; then GitHub says when it closed.
        let closed = gh.now + 3_600
        gh.now += 3 * 86_400
        appState.prStatus[id] = nil
        let after = service()
        after.noteSettings()
        #expect(after.state.repos["o/r"]?.held == [.init(pr: 7, from: closed - 3_600)])
        gh.prs["o/r"] = [.init(number: 7, branch: "b7", createdAt: closed - 7_200, closedAt: closed)]
        await after.refresh()
        #expect(after.state.repos["o/r"]?.held.map(\.to) == [closed])
        #expect(day(after, "2026-03-22")["unasked_suites"] == .null)

        // Ask me isn't Hold: Crow may still update that PR's branch.
        session("o/r", 8, setting: .ask)
        // A PR nobody has read isn't noted as held.
        appState.prStatus[session("o/r", 9, setting: .hold)] = nil
        after.noteSettings()
        #expect(after.state.repos["o/r"]?.held.map(\.pr) == [7])
    }

    /// The label stays off a Ship PR that has `ci:full`, so crowd's own note
    /// is the only record of when its clock started.
    @Test func shipIsNotedWhenItIsChosenAndStartsCrowsClock() async {
        let id = session("o/r", 7, setting: .ask)
        let service = service()
        service.noteSettings()
        #expect(service.state.repos["o/r"] == nil, "Ask me isn't noted")

        let approved = gh.now
        gh.now += 300 * 60
        appState.sessions[appState.sessions.firstIndex { $0.id == id }!].mergeSetting = .init(mode: .ship, source: .set)
        service.noteSettings()
        #expect(service.state.repos["o/r"]?.shipped == [.init(pr: 7, from: gh.now)])

        gh.now += 4 * 60
        gh.prs["o/r"] = [.init(
            number: 7, branch: "b7", createdAt: approved - 600, mergedAt: gh.now, closedAt: gh.now,
            reviews: [.init(at: approved, reviewer: "kim")])]
        appState.prStatus[id]?.isOpen = false
        service.noteSettings()
        #expect(service.state.repos["o/r"]?.shipped.map(\.to) == [gh.now])
        await service.refresh()
        let today = day(service, MergeNumbers.day(of: gh.now))
        #expect(today["ship_to_merge_minutes"] == .double(4))
        #expect(today["person_wait_minutes"] == .double(300))
        #expect(today["needed_person"] == .int(1))
    }

    /// A session's setting is its first PR link's: that is the one Crow merges
    /// or holds.
    @Test func aSecondPRLinkTakesNoneOfTheSetting() {
        for (setting, first) in [(SessionAutonomy.ship, 7), (.hold, 17)] {
            let id = session("o/r", first, setting: setting)
            appState.links[id]?.append(SessionLink(
                sessionID: id, label: "PR", url: "https://github.com/o/r/pull/\(first + 1)", linkType: .pr))
        }
        let service = service()
        service.noteSettings()
        #expect(service.state.repos["o/r"]?.shipped.map(\.pr) == [7])
        #expect(service.state.repos["o/r"]?.held.map(\.pr) == [17])
    }

    /// The file a crowd from before the split wrote: its days' waits hold a
    /// person's time too, and its alert has a number that is gone.
    @Test func anOlderFileKeepsItsNotesAndCountsItsDaysAgain() async throws {
        let held = gh.now - 86_400
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"heldSince":\(held.timeIntervalSinceReferenceDate),"repos":{"o/r":{
          "days":[{"day":"2026-03-18","suites":3,"merged":6,"branchUpdates":2,"waits":[840],"unmatchedRuns":0,"complete":true}],
          "held":[{"pr":9,"from":\(held.timeIntervalSinceReferenceDate)}],
          "alerts":[{"metric":"approval_to_merge_minutes","since":1,"value":840,"normal":58},
                    {"metric":"suites_per_merged_pr","since":1,"value":4,"normal":2}],
          "gatedWorkflows":[]}}}
        """.utf8).write(to: url)
        session("o/r", 1)
        let service = service()
        #expect(service.state.repos["o/r"]?.held == [.init(pr: 9, from: held)])
        #expect(service.state.repos["o/r"]?.alerts.map(\.metric) == [.suites])
        #expect(day(service, "2026-03-18")["suites"] == .int(3), "the other counts stay until the read")
        #expect(day(service, "2026-03-18")["complete"] == .bool(true))
        for row in [day(service, "2026-03-18"), row(service)["recent"]?.objectValue ?? [:]] {
            #expect(row["merged"] == .int(6))
            for key in ["ship_to_merge_minutes", "person_wait_minutes", "needed_person"] {
                #expect(row[key] == .null, "\(key) isn't known yet, so not 0")
            }
        }

        gh.merge("o/r", 1, day: "2026-03-18")
        await service.refresh()
        #expect(day(service, "2026-03-18")["ship_to_merge_minutes"] == .double(10))
        #expect(day(service, "2026-03-18")["needed_person"] == .int(0))
        #expect(self.service().state == service.state, "and only once")
    }

    /// The file a crowd wrote whose Ship to merge still held later reviews: the
    /// same fields, and no rule.
    @Test func daysCountedByTheLastRuleAreCountedAgainOnce() async throws {
        session("o/r", 1, setting: .ship)
        session("o/r", 9, setting: .hold)
        gh.merge("o/r", 1, day: "2026-03-18", wait: 60)
        // New work 20 minutes after the approval, never reviewed again.
        let merged = MergeNumbers.start(ofDay: "2026-03-18")!.addingTimeInterval(6 * 3_600)
        gh.prs["o/r"]?[0].pushes["b"] = .init(at: merged - 40 * 60, isBranchUpdate: false)
        let first = service()
        first.noteSettings()
        await first.refresh()
        #expect(day(first, "2026-03-18")["ship_to_merge_minutes"] == .double(20))
        #expect(day(first, "2026-03-18")["person_wait_minutes"] == .double(40))

        var file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var repos = try #require(file["repos"] as? [String: [String: Any]])
        #expect(repos["o/r"]?.removeValue(forKey: "waitRule") as? Int == MergeNumbers.waitRule)
        repos["o/r"]?["alerts"] = [
            ["metric": "ship_to_merge_minutes", "since": 1, "value": 90, "normal": 20],
            ["metric": "suites_per_merged_pr", "since": 1, "value": 4, "normal": 2],
        ]
        file["repos"] = repos
        try JSONSerialization.data(withJSONObject: file).write(to: url)

        let after = service()
        #expect(after.state.repos["o/r"]?.shipped == first.state.repos["o/r"]?.shipped)
        #expect(after.state.repos["o/r"]?.held == first.state.repos["o/r"]?.held)
        #expect(after.state.repos["o/r"]?.shipped.map(\.pr) == [1])
        #expect(after.state.repos["o/r"]?.alerts.map(\.metric) == [.suites], "its normal was the old rule's")
        for key in ["ship_to_merge_minutes", "person_wait_minutes", "needed_person"] {
            #expect(day(after, "2026-03-18")[key] == .null, "\(key) isn't known yet, so not 0")
        }
        // Saved before the read, as when a setting is noted, they stay unknown.
        session("o/r", 10, setting: .hold)
        after.noteSettings()
        #expect(day(service(), "2026-03-18")["ship_to_merge_minutes"] == .null)

        gh.reads = []
        await after.refresh()
        #expect(gh.reads.count == 30)
        #expect(day(after, "2026-03-18")["ship_to_merge_minutes"] == .double(20))
        gh.reads = []
        gh.now += 900
        await service().refresh()
        #expect(gh.reads == ["o/r all 2026-03-20"], "and only once")
    }

    @Test func aRepoThatMergesWithoutReviewNeedsNoSecondOne() async {
        session("o/r", 1)
        gh.merge("o/r", 1, day: "2026-03-18", wait: 60)
        let merged = MergeNumbers.start(ofDay: "2026-03-18")!.addingTimeInterval(6 * 3_600)
        gh.prs["o/r"]?[0].pushes["b"] = .init(at: merged - 40 * 60, isBranchUpdate: false)
        let config = AppConfig(workspaces: [WorkspaceInfo(name: "w", mergeWithoutReviewRepos: ["O/*"])])
        let service = MergeNumbersService(appState: appState, url: url, io: gh.io(), configProvider: { config })
        await service.refresh()
        #expect(day(service, "2026-03-18")["ship_to_merge_minutes"] == .double(60))
        #expect(day(service, "2026-03-18")["needed_person"] == .int(0))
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
        let dismissed = ["merge_alert:o/r": InboxDismissal(at: gh.now, ids: service.alertIDs(repo: "O/R"))]
        #expect(service.alertsJSON(dismissed: dismissed) == .array([]))
        #expect(service.alertsJSON(dismissed: ["merge_alert:o/r": InboxDismissal(at: gh.now, ids: ["older"])])
            == service.alertsJSON(), "a dismissal of an earlier alert hides nothing")

        gh.now += 86_400
        for hour in 1...6 {
            gh.merge("o/r", number, day: "2026-03-21", hour: Double(hour) + 1, suites: 4)
            number += 1
        }
        await service.refresh()
        #expect(service.alertsJSON().arrayValue?.first?.objectValue?["since"] == since, "the same one the next day")
        #expect(service.alertsJSON(dismissed: dismissed) == .array([]), "still dismissed")

        gh.now += 86_400
        for hour in 1...6 {
            gh.merge("o/r", number, day: "2026-03-22", hour: Double(hour) + 1)
            number += 1
        }
        await service.refresh()
        #expect(service.alertsJSON() == .array([]))
    }

    // MARK: GitHub's answers

    @Test func aTimelineBecomesLabelsPushesAndReviews() throws {
        func when(_ minute: String) -> Date { ISO8601DateFormatter().date(from: minute + ":00Z")! }
        func commit(_ oid: String, _ subject: String, authored: String = "2026-03-01T00:00:00Z") -> String {
            #"{"oid":"\#(oid)","authoredDate":"\#(authored)","committedDate":"2026-03-10T01:00:00Z","#
                + #""messageHeadline":"\#(subject)","additions":3,"deletions":1}"#
        }
        let text = """
        {"data":{"search":{"issueCount":40,"pageInfo":{"hasNextPage":true,"endCursor":"c1"},"nodes":[{
          "number":5,"updatedAt":"2026-03-10T09:00:00Z","headRefName":"b5","isCrossRepository":false,"createdAt":"2026-03-10T00:00:00Z",
          "mergedAt":"2026-03-10T09:00:00Z","closedAt":"2026-03-10T09:00:00Z",
          "timelineItems":{"nodes":[
            {"__typename":"PullRequestCommit","commit":\(commit("m1", "Merge branch 'main' into b5"))},
            {"__typename":"HeadRefForcePushedEvent","createdAt":"2026-03-10T02:00:00Z",
             "beforeCommit":\(commit("w1", "Add prices")),"afterCommit":\(commit("w2", "Add prices"))},
            {"__typename":"HeadRefForcePushedEvent","createdAt":"2026-03-10T03:00:00Z",
             "beforeCommit":null,"afterCommit":\(commit("w3", "Add prices"))},
            {"__typename":"LabeledEvent","createdAt":"2026-03-10T04:00:00Z","lbl":{"name":"ci:full"}},
            {"__typename":"UnlabeledEvent","createdAt":"2026-03-10T03:30:00Z","lbl":null},
            {"__typename":"ConvertToDraftEvent","createdAt":"2026-03-10T04:10:00Z"},
            {"__typename":"ReadyForReviewEvent","createdAt":"2026-03-10T04:20:00Z"}
          ]},
          "reviewItems":{"nodes":[
            {"__typename":"ReviewRequestedEvent","createdAt":"2026-03-10T04:21:00Z",
             "requestedReviewer":{"__typename":"User","login":"kim"}},
            {"__typename":"ReviewRequestedEvent","createdAt":"2026-03-10T04:22:00Z",
             "requestedReviewer":{"__typename":"Team"}},
            {"__typename":"ReviewRequestedEvent","createdAt":"2026-03-10T04:23:00Z",
             "requestedReviewer":{"__typename":"Bot"}},
            {"__typename":"ReviewRequestRemovedEvent","createdAt":"2026-03-10T04:24:00Z","requestedReviewer":null},
            {"__typename":"PullRequestReview","id":"r1","state":"COMMENTED","submittedAt":"2026-03-10T04:30:00Z",
             "author":{"login":"kim"},"commit":{"oid":"w2"}},
            {"__typename":"PullRequestReview","id":"r2","state":"DISMISSED","submittedAt":"2026-03-10T04:40:00Z",
             "author":{"login":"lee"},"commit":{"oid":"w2"}},
            {"__typename":"ReviewDismissedEvent","createdAt":"2026-03-10T04:50:00Z",
             "previousReviewState":"CHANGES_REQUESTED","review":{"id":"r2"}},
            {"__typename":"PullRequestReview","id":"r3","state":"APPROVED","submittedAt":"2026-03-10T05:00:00Z",
             "author":null,"commit":null}
          ]}},{}]}}}
        """
        let page = try MergeNumbersParse.prs(text)
        #expect(page.next == "c1")
        #expect(page.total == 40)
        #expect(page.updated == [ISO8601DateFormatter().date(from: "2026-03-10T09:00:00Z")!])
        let pr = try #require(page.prs.first)
        #expect(page.prs.count == 1)
        #expect(pr.pushes.mapValues(\.isBranchUpdate) == ["m1": true, "w1": false, "w2": true, "w3": false])
        #expect(pr.labelEvents.map(\.name) == ["ci:full"])
        #expect(!pr.hasReviewDecision)
        #expect(pr.pushes["w1"] == .init(at: when("2026-03-10T01:00"), isBranchUpdate: false), "replaced, so no place")
        #expect(pr.pushes["w2"]?.workAt == when("2026-03-10T02:00"), "a force-push is the head from then on")
        #expect(pr.reviews == [
            .init(at: when("2026-03-10T04:30"), reviewer: "kim", verdict: .comment, commit: "w2"),
            .init(at: when("2026-03-10T04:40"), reviewer: "lee", verdict: .changesRequested, commit: "w2",
                  dismissedAt: when("2026-03-10T04:50")),
            .init(at: when("2026-03-10T05:00"), reviewer: ""),
        ])
        #expect(pr.reviewRequests == [
            .init(at: when("2026-03-10T04:21"), reviewer: "kim"), .init(at: when("2026-03-10T04:22"), reviewer: nil),
            .init(at: when("2026-03-10T04:24"), reviewer: nil, removed: true),
        ], "an App isn't a person to wait for")
        #expect(pr.draftEvents.map(\.draft) == [true, false])
        #expect(pr.usesFullSuiteLabel)
    }

    /// Only GitHub's order says what came after an approved commit, and which
    /// commits a force-push merely moved.
    @Test func thePRsCommitsKeepTheirOrder() throws {
        func when(_ minute: String) -> Date { ISO8601DateFormatter().date(from: "2026-03-10T\(minute):00Z")! }
        func commit(_ oid: String, _ authored: String, _ committed: String, _ subject: String = "Add prices") -> String {
            #"{"oid":"\#(oid)","authoredDate":"2026-03-10T\#(authored):00Z","committedDate":"2026-03-10T\#(committed):00Z","#
                + #""messageHeadline":"\#(subject)","additions":3,"deletions":1}"#
        }
        func listed(_ commit: String) -> String { #"{"__typename":"PullRequestCommit","commit":\#(commit)}"# }
        let text = """
        {"data":{"search":{"issueCount":1,"pageInfo":{"hasNextPage":false},"nodes":[{
          "number":5,"updatedAt":"2026-03-10T09:00:00Z","headRefName":"b5","createdAt":"2026-03-10T00:00:00Z",
          "mergedAt":"2026-03-10T09:00:00Z","reviewDecision":"APPROVED",
          "timelineItems":{"nodes":[
            \(listed(commit("moved", "01:00", "02:59"))),\(listed(commit("head", "01:10", "02:59", "Add tests"))),
            {"__typename":"HeadRefForcePushedEvent","createdAt":"2026-03-10T03:00:00Z",
             "beforeCommit":\(commit("old", "01:10", "01:10", "Add tests")),
             "afterCommit":\(commit("head", "01:10", "02:59", "Add tests"))},
            \(listed(commit("update", "05:00", "05:00", "Merge branch 'main' into b5"))),
            \(listed(commit("fix", "04:50", "05:10", "Fix the total")))
          ]},
          "reviewItems":{"nodes":[
            {"__typename":"PullRequestReview","id":"r1","state":"APPROVED","submittedAt":"2026-03-10T04:00:00Z",
             "author":{"login":"kim"},"commit":{"oid":"update"}}
          ]}}]}}}
        """
        let pr = try #require(try MergeNumbersParse.prs(text).prs.first)
        #expect(pr.hasReviewDecision)
        #expect(pr.pushes == [
            "moved": .init(at: when("02:59"), isBranchUpdate: false, workAt: when("01:00"), place: 0),
            "head": .init(at: when("03:00"), isBranchUpdate: true, place: 1),
            "old": .init(at: when("01:10"), isBranchUpdate: false),
            "update": .init(at: when("05:00"), isBranchUpdate: true, place: 2),
            "fix": .init(at: when("05:10"), isBranchUpdate: false, place: 3),
        ])
        let day = MergeNumbers.count(
            runs: [], prs: [pr], labelGated: false, held: [], shipped: [.init(pr: 5, from: when("00:00"))],
            heldSince: nil, days: ["2026-03-10"], now: when("23:00"))[0]
        #expect(day.waits == [70], "approved at 4:00, and the fix replayed at 5:10 was never reviewed")
        #expect(day.personWaits == [230])
    }

    @Test func anErrorAnswerIsNotAnEmptyOne() {
        #expect(throws: (any Error).self) { try MergeNumbersParse.prs(#"{"errors":[{"message":"no"}]}"#) }
        #expect(throws: (any Error).self) { try MergeNumbersParse.runs("", repo: "o/r") }
    }

    /// GitHub's PR search, two to a page: sorted by last update, with PRs that
    /// can change between two pages.
    final class SearchShell: ShellRunner, @unchecked Sendable {
        let lock = NSLock()
        var updated: [Int: Date]
        var searches: [String] = []
        /// Called before each answer, with its number from 1.
        let change: (Int, inout [Int: Date]) -> Void

        init(_ updated: [Int: Date], change: @escaping (Int, inout [Int: Date]) -> Void) {
            self.updated = updated
            self.change = change
        }

        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            lock.withLock {
                func value(_ key: String) -> String? {
                    args.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
                }
                let search = value("search") ?? ""
                searches.append(search)
                change(searches.count, &updated)
                let from = search.split(separator: " ").first { $0.hasPrefix("updated:>=") }
                    .flatMap { ISO8601DateFormatter().date(from: String($0.dropFirst(10))) } ?? .distantPast
                let all = updated.filter { $0.value >= from }.sorted { ($0.value, $0.key) < ($1.value, $1.key) }
                let offset = value("after").flatMap(Int.init) ?? 0
                let nodes = all.dropFirst(offset).prefix(2).map {
                    #"{"number":\#($0.key),"headRefName":"b","createdAt":"2026-03-01T00:00:00Z","#
                        + #""updatedAt":"\#(CIQueueController.iso($0.value))","timelineItems":{"nodes":[]}}"#
                }
                return #"{"data":{"search":{"issueCount":\#(all.count),"pageInfo":{"hasNextPage":"#
                    + #"\#(offset + 2 < all.count),"endCursor":"\#(offset + 2)"},"nodes":["#
                    + nodes.joined(separator: ",") + "]}}}"
            }
        }
    }

    @Test func aPRUpdatedWhileTheOthersAreReadIsStillRead() async throws {
        let now = gh.now
        let old = Dictionary(uniqueKeysWithValues: (1...6).map { ($0, now - Double(20 - $0) * 86_400) })
        // Before the second page: PR 1, already read, and PR 4, not read yet.
        let shell = SearchShell(old) { answer, updated in
            if answer == 2 { (updated[1], updated[4]) = (now + 5, now + 6) }
        }
        let prs = try await MergeNumbersService.IO.live(shell: shell, now: { now }).prs("o/r", now - 30 * 86_400)
        #expect(Set(prs.map(\.number)) == Set(1...6))
        #expect(shell.searches.allSatisfy { $0.hasSuffix("sort:updated-asc") && !$0.contains("..") })
    }

    @Test func aPlaceThatMovedInTheNewestPRsFailsTheReadInsteadOfLosingOne() async throws {
        // All just updated, so only page numbers tell them apart.
        let now = gh.now
        let recent = Dictionary(uniqueKeysWithValues: (1...5).map { ($0, now - Double(10 - $0)) })
        let moved = SearchShell(recent) { answer, updated in if answer == 2 { updated[1] = now + 5 } }
        await #expect(throws: (any Error).self) {
            try await MergeNumbersService.IO.live(shell: moved, now: { now }).prs("o/r", now - 3_600)
        }
        let still = SearchShell(recent) { _, _ in }
        #expect(try await MergeNumbersService.IO.live(shell: still, now: { now }).prs("o/r", now - 3_600).count == 5)
    }

    @Test func aDayWithMoreRunsThanGitHubListsIsReadInHalves() async throws {
        final class Busy: ShellRunner, @unchecked Sendable {
            let lock = NSLock()
            var windows: [String] = []
            func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
                let window = args.first { $0.hasPrefix("created=") } ?? ""
                lock.withLock { if !windows.contains(window) { windows.append(window) } }
                let whole = window.hasSuffix("T00:00:00Z..2026-03-10T23:59:59Z")
                let row = #"{"id":1,"path":"ci.yml","branch":"b","sha":"s","at":"2026-03-10T00:00:00Z","from":"o/r"}"#
                return "[" + Array(repeating: row, count: whole ? 100 : 60).joined(separator: ",") + "]"
            }
        }
        let shell = Busy()
        let start = MergeNumbers.start(ofDay: "2026-03-10")!
        let runs = try await MergeNumbersService.IO.live(shell: shell).runs("o/r", nil, start, start + 86_399)
        #expect(runs.count == 120)
        #expect(shell.windows.dropFirst() == [
            "created=2026-03-10T00:00:00Z..2026-03-10T11:59:59Z", "created=2026-03-10T12:00:00Z..2026-03-10T23:59:59Z",
        ])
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
