import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// GitHub as ``ReleaseWatcher`` sees it, and a clock: an invented repo whose
/// tag, runs and release a test sets. It fails the test on anything but a read,
/// unless the test says what a write does (``onPost``).
final class ReleaseWatchFixture: @unchecked Sendable {
    static let planned = String(repeating: "a", count: 40)
    static let other = String(repeating: "b", count: 40)
    static let versionURL = "https://api.example.com/version"

    struct Job {
        var name: String
        var status = "completed"
        var conclusion: String?
        var ran = true
    }

    struct Run {
        var id: Int
        var workflow = "deploy.yml"
        var event = "push"
        var tag = "v0.6.0"
        var commit = ReleaseWatchFixture.planned
        var status = "completed"
        var conclusion: String?
        var attempt = 1
        var started: Date
        var minutes = 10
        var jobs: [Job] = []
    }

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("release-watch-\(UUID().uuidString)")
    private let lock = NSLock()
    private var _calls: [[String]] = []
    private var _urlReads: [String] = []
    private var _posts: [String] = []
    /// What GitHub was asked to do, by path.
    var posts: [String] { lock.withLock { _posts } }
    /// What a `POST` does. Nil: none may come.
    var onPost: ((_ path: String) throws -> Void)?
    var calls: [[String]] { lock.withLock { _calls } }
    var urlReads: [String] { lock.withLock { _urlReads } }

    var now = Date(timeIntervalSince1970: 1_780_000_000)
    var tag: String?
    var annotated = false
    var runs: [Run] = []
    /// Nil: GitHub has no release for the tag.
    var files: [String]?
    var draft = false
    var offline = false
    var version: Result<String, ReleaseError> = .success(#"{"build":{"version":"0.5.9"}}"#)
    /// Runs before each answer of GitHub's.
    var beforeAnswer: (@Sendable (_ path: String) async -> Void)?
    let id = try! ReleaseID("acme/api@v0.6.0")

    deinit { try? FileManager.default.removeItem(at: folder) }

    lazy var store = ReleaseStore(directory: folder, log: { _ in })

    /// A new one on the same files is a restarted crowd.
    func watcher(handsOn: Bool = false) -> ReleaseWatcher {
        ReleaseWatcher(
            store: ReleaseStore(directory: folder, log: { _ in }),
            io: .init(
                gh: { [self] args in
                    await beforeAnswer?(args[3])
                    return try answer(args)
                },
                readURL: { [self] url in lock.withLock { _urlReads.append(url) }; return version }),
            handsOn: { handsOn }, now: { [self] in now }, log: { _ in })
    }

    /// Its waits pass at once on this clock.
    func runner(_ watcher: ReleaseWatcher?, isOn: @escaping @Sendable () -> Bool = { true }) -> ReleaseRunner {
        ReleaseRunner(
            store: ReleaseStore(directory: folder, log: { _ in }), watcher: watcher,
            io: .init(
                gh: { [self] args in
                    guard args.count == 4, Array(args[0..<3]) == ["api", "--method", "POST"] else { return try answer(args) }
                    lock.withLock { _posts.append(args[3]) }
                    guard let onPost else {
                        Issue.record("GitHub was asked to do something: \(args[3])")
                        throw ReleaseError("refused")
                    }
                    try onPost(args[3])
                    return "{}"
                },
                sleep: { [self] in now = now.addingTimeInterval($0) }),
            isOn: isOn, now: { [self] in now }, log: { _ in })
    }

    func service(_ watcher: ReleaseWatcher, runner: ReleaseRunner? = nil, approving: Bool = false) -> ReleaseRPC {
        ReleaseRPC(
            store: store,
            planner: ReleasePlanner(io: .init(clone: { _ in nil }, git: { _, _ in "" }, gh: { _ in "" })),
            watcher: watcher, runner: runner, approving: { approving }, now: { [self] in now })
    }

    func plan(_ recipe: String?, allow: Bool = true) throws {
        try store.transaction { store in
            var record = ReleaseRecord(
                id: id, commit: Self.planned, createdAt: now, since: "v0.5.9", sinceCommit: Self.other, changes: [])
            if let recipe {
                var history = ReleaseRecipeHistory(repo: id.repo)
                let parsed = try ReleaseRecipe(json: JSONDecoder().decode(JSONValue.self, from: Data(recipe.utf8)))
                _ = history.save(parsed, at: now, session: nil)
                try store.save(history)
                record.recipeVersion = 1
                record.addReads(parsed.reads, fromRecipe: true, planned: true, at: now)
            }
            try store.save(record)
            if allow {
                var allowed = ReleaseAllowedURLs(repo: id.repo)
                allowed.urls = [.init(url: Self.versionURL, at: now)]
                try store.save(allowed)
            }
        }
    }

    func setRecipe(_ recipe: String) throws {
        try store.transaction { store in
            var history = try store.recipe(id.repo) ?? ReleaseRecipeHistory(repo: id.repo)
            _ = history.save(
                try ReleaseRecipe(json: JSONDecoder().decode(JSONValue.self, from: Data(recipe.utf8))), at: now, session: nil)
            try store.save(history)
        }
    }

    /// Another release of the repo, tagged now at a commit of its own.
    func anotherRelease(_ version: String, state: ReleaseWatch.State) throws -> ReleaseID {
        let another = try ReleaseID(repo: id.repo, version: version)
        try store.transaction { store in
            var record = ReleaseRecord(
                id: another, commit: Self.other, createdAt: now, since: id.version, sinceCommit: Self.planned, changes: [])
            record.watch = ReleaseWatch(at: now, state: state, detail: "")
            record.watch?.tag = .init(commit: Self.other, seenAt: now)
            record.watch?.ended = true
            if state == .live { record.live = ReleaseLive(at: now, evidence: "", recipeVersion: 1) }
            try store.save(record)
        }
        return another
    }

    var record: ReleaseRecord { try! store.transaction { try $0.record(id)! } }
    var watch: ReleaseWatch { record.watch! }
    var states: [ReleaseWatch.State] { watch.history.map(\.state) }

    func wait(minutes: Double) { now = now.addingTimeInterval(minutes * 60) }

    /// The deploy workflow's run, with its three jobs.
    func deployRun(
        _ deploy: (status: String, conclusion: String?, ran: Bool), build: String = "success", smoke: String? = nil,
        done: Bool = true, conclusion: String? = "success"
    ) -> Run {
        Run(
            id: 700, status: done ? "completed" : "in_progress", conclusion: done ? conclusion : nil, started: now,
            jobs: [
                Job(name: "Build", conclusion: build),
                Job(name: "Deploy to production", status: deploy.status, conclusion: deploy.conclusion, ran: deploy.ran),
                smoke.map { Job(name: "Smoke test", conclusion: $0) },
            ].compactMap { $0 })
    }

    // MARK: Answers

    private func answer(_ args: [String]) throws -> String {
        lock.withLock { _calls.append(args) }
        // The only shape of call that can't change anything on GitHub.
        guard args.count >= 4, Array(args[0..<3]) == ["api", "--method", "GET"], args[3].hasPrefix("repos/acme/api/"),
              stride(from: 4, to: args.count, by: 2).allSatisfy({ args[$0] == "-f" }) else {
            Issue.record("not a read: gh \(args.joined(separator: " "))")
            throw ReleaseError("refused")
        }
        if offline { throw ReleaseError("gh exited 1: error connecting to api.github.com") }
        let fields = Dictionary(uniqueKeysWithValues: stride(from: 5, to: args.count, by: 2).map { index in
            let pair = args[index].split(separator: "=", maxSplits: 1).map(String.init)
            return (pair[0], pair[1])
        })
        let path = String(args[3].dropFirst("repos/acme/api/".count))
        func json(_ value: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        }
        if path == "git/matching-refs/tags/v0.6.0" {
            // GitHub matches by prefix, so a release candidate comes too.
            var refs: [[String: Any]] = [["ref": "refs/tags/v0.6.0-rc.1", "object": ["type": "commit", "sha": Self.other]]]
            if let tag {
                refs.append(["ref": "refs/tags/v0.6.0", "object": annotated
                    ? ["type": "tag", "sha": String(repeating: "c", count: 40)] : ["type": "commit", "sha": tag]])
            }
            return try json(refs)
        }
        if path.hasPrefix("git/tags/"), let tag { return try json(["object": ["type": "commit", "sha": tag]]) }
        if path == "releases/tags/v0.6.0" {
            guard let files else { throw ReleaseError("gh exited 1: gh: Not Found (HTTP 404)") }
            return try json([
                "html_url": "https://github.com/acme/api/releases/tag/v0.6.0", "draft": draft,
                "assets": files.map { ["name": $0, "state": "uploaded"] },
            ])
        }
        func run(_ run: Run) -> [String: Any] {
            [
                "id": run.id, "html_url": "https://github.com/acme/api/actions/runs/\(run.id)", "status": run.status,
                "conclusion": run.conclusion ?? NSNull(), "event": run.event, "head_branch": run.tag,
                "head_sha": run.commit, "run_attempt": run.attempt, "run_started_at": SharedISO8601.plain.string(from: run.started),
                // GitHub moves this one again months later.
                "updated_at": "2030-01-01T00:00:00Z",
            ]
        }
        if path.hasPrefix("actions/runs/"), let id = Int(path.dropFirst("actions/runs/".count)), let found = runs.first(where: { $0.id == id }) {
            return try json(run(found))
        }
        if path.hasPrefix("actions/workflows/"), path.hasSuffix("/runs") {
            let workflow = path.split(separator: "/")[2]
            let found = runs.filter {
                $0.workflow == workflow && (fields["status"] == nil || $0.status == fields["status"])
                    && (fields["head_sha"] == nil || $0.commit == fields["head_sha"])
            }
            return try json(["workflow_runs": found.map(run)])
        }
        if path.hasPrefix("actions/runs/"), path.hasSuffix("/jobs"), let id = Int(path.split(separator: "/")[2]),
           let run = runs.first(where: { $0.id == id }) {
            return try json(["jobs": run.jobs.map { job in
                [
                    "name": job.name, "status": job.status, "conclusion": job.conclusion ?? NSNull(),
                    "html_url": "https://github.com/acme/api/job/1", "runner_name": job.ran ? "runner" : NSNull(),
                    "steps": job.ran ? [["name": "Run"]] : [],
                    "completed_at": job.status == "completed"
                        ? SharedISO8601.plain.string(from: run.started.addingTimeInterval(Double(run.minutes) * 60)) : NSNull(),
                ] as [String: Any]
            }])
        }
        Issue.record("nothing answers \(path)")
        throw ReleaseError("gh exited 1: gh: Not Found (HTTP 404)")
    }

    // MARK: Recipes

    static let deployRecipe = """
        {"tag_starts": [{"workflow": "deploy.yml", "does": "Deploys"}],
         "deploy": {"kind": "github_job", "workflow": "deploy.yml", "job": "Deploy to production"},
         "live": [{"kind": "version_url", "url": "\(versionURL)", "field": "build.version"}],
         "known_red": [{"workflow": "deploy.yml", "job": "Smoke test", "why": "Needs a VPN"}],
         "lane": "acme-prod"}
        """
    static let publishRecipe = """
        {"tag_starts": [{"workflow": "deploy.yml", "does": "Builds and publishes"}],
         "publish": {"kind": "release_files", "files": ["api-{version}.zip", "api-{tag}.txt"]}}
        """
    static let published = ["api-0.6.0.zip", "api-v0.6.0.txt"]
}

private typealias Fixture = ReleaseWatchFixture
private let passed = (status: "completed", conclusion: "success" as String?, ran: true)
private let skipped = (status: "completed", conclusion: "skipped" as String?, ran: false)
private let going = (status: "in_progress", conclusion: nil as String?, ran: true)

@Suite("ReleaseWatch: the tag (crow#2016)")
struct ReleaseWatchTagTests {
    @Test(arguments: [false, true])
    func aTagAtThePlannedCommitIsNoticedWhoeverPushedIt(annotated: Bool) async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        let watcher = github.watcher()
        await watcher.look(github.id)
        #expect(github.watch.state == .planned)
        #expect(github.watch.tag == nil)

        github.wait(minutes: 5)
        github.annotated = annotated
        github.tag = Fixture.planned
        await watcher.look(github.id)
        #expect(github.watch.state == .tagged)
        #expect(github.watch.tag == .init(commit: Fixture.planned, seenAt: github.now))
        #expect(github.states == [.planned, .tagged])
    }

    @Test func aTagAtAnotherCommitIsReportedAndNeverFollowed() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.other
        // Its run deployed, and the version is live: still not this release.
        var run = github.deployRun(passed)
        run.commit = Fixture.other
        github.runs = [run]
        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        await github.watcher().look(github.id)
        #expect(github.watch.state == .taggedElsewhere)
        #expect(github.watch.detail.contains("bbbbbbbbbbbb"))
        #expect(github.record.run == nil && github.record.live == nil)
        #expect(github.urlReads.isEmpty)
        #expect(!github.calls.contains { $0[3].contains("/actions/") })
    }

    @Test func aRunOfAnotherTagOrStartedByHandIsNotTheTagsRun() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        var candidate = github.deployRun(passed), byHand = github.deployRun(passed)
        candidate.tag = "v0.6.0-rc.1"
        byHand.event = "workflow_dispatch"
        github.runs = [candidate, byHand]
        await github.watcher().look(github.id)
        #expect(github.watch.state == .tagged)
        #expect(github.record.run == nil)
    }

    @Test func aTaggedReleaseCantBePlannedAgain() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        let watcher = github.watcher()
        await watcher.look(github.id)
        let words = await refusal { _ = try await github.service(watcher).plan(["release": .string("acme/api@v0.6.0")]) }
        #expect(words.contains("past planning"))
    }

    @Test func aTagDeletedAfterItsRunStartedDoesntEndTheRelease() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(going, done: false)]
        let watcher = github.watcher()
        await watcher.look(github.id)
        github.tag = nil
        await watcher.look(github.id)
        #expect(github.watch.state == .running)
        #expect(github.watch.problem?.contains("was deleted") == true)
    }
}

@Suite("ReleaseWatch: the outcome of a deploy (crow#2016)")
struct ReleaseWatchDeployTests {
    private func looked(_ change: (Fixture) -> Void) async throws -> Fixture {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        change(github)
        await github.watcher().look(github.id)
        return github
    }

    @Test func aRunUnderWay() async throws {
        let github = try await looked { $0.runs = [$0.deployRun(going, done: false)] }
        #expect(github.watch.state == .running)
        #expect(github.record.run?.deployStatus == "in_progress")
        #expect(github.urlReads.isEmpty)
    }

    @Test func aJobBeforeTheDeployFailed() async throws {
        let github = try await looked { $0.runs = [$0.deployRun(skipped, build: "failure", conclusion: "failure")] }
        #expect(github.watch.state == .failedBeforeDeploy)
        #expect(github.watch.detail.contains("production is unchanged") && github.watch.detail.contains("'Build'"))
        #expect(github.record.live == nil && github.urlReads.isEmpty)
    }

    /// Cancelled while it waited for a runner: it changed nothing.
    @Test func aRunCancelledBeforeTheDeployStarted() async throws {
        let github = try await looked {
            $0.runs = [$0.deployRun((status: "completed", conclusion: "cancelled", ran: false), conclusion: "cancelled")]
        }
        #expect(github.watch.state == .failedBeforeDeploy)
    }

    @Test(arguments: ["failure", "cancelled", "timed_out"])
    func theDeployJobFailed(conclusion: String) async throws {
        let github = try await looked {
            $0.runs = [$0.deployRun((status: "completed", conclusion: conclusion, ran: true), conclusion: "failure")]
        }
        #expect(github.watch.state == .deployFailed)
        // Production may have changed partway, so it says what is live now.
        #expect(github.watch.detail.contains("still answers 0.5.9"))
        #expect(github.record.live == nil)
    }

    @Test func liveOnceTheVersionURLSaysSo() async throws {
        let github = try await looked { $0.runs = [$0.deployRun(passed)] }
        #expect(github.watch.state == .cantTell)
        #expect(github.watch.reason == .notSeenLive)
        github.wait(minutes: 3)
        github.version = .success(#"{"build":{"version":"v0.6.0"}}"#)
        await github.watcher().look(github.id)
        #expect(github.watch.state == .live)
        #expect(github.watch.ended)
        #expect(github.record.live?.at == github.now)
        #expect(github.record.live?.evidence.contains(Fixture.versionURL) == true)
    }

    /// The case that started this: the run is red, and the deploy passed.
    @Test func aRedRunWhoseDeployPassedIsLive() async throws {
        let github = try await looked {
            $0.runs = [$0.deployRun(passed, smoke: "failure", conclusion: "failure")]
            $0.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        }
        #expect(github.watch.state == .live)
        #expect(github.record.run?.conclusion == "failure")
        #expect(github.record.run?.deployConclusion == "success")
        #expect(github.watch.redJobs.map(\.job) == ["Smoke test"])
        #expect(github.watch.redJobs.first?.known == "Needs a VPN")
    }

    @Test func aJobNobodyExpectedToFailMakesItLiveWithAFailedCheck() async throws {
        let github = try await looked {
            var run = $0.deployRun(passed, conclusion: "failure")
            run.jobs.append(.init(name: "Integration", conclusion: "failure"))
            $0.runs = [run]
            $0.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        }
        #expect(github.watch.state == .liveWithFailedCheck)
        #expect(github.watch.redJobs.first?.known == nil)
        #expect(github.record.live != nil)
        #expect(!github.watch.ended)
    }

    @Test func aRunSomeoneRanAgainChangesTheOutcome() async throws {
        let github = try await looked {
            $0.runs = [$0.deployRun((status: "completed", conclusion: "failure", ran: true), conclusion: "failure")]
        }
        github.wait(minutes: 20)
        github.runs = [github.deployRun(passed)]
        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        await github.watcher().look(github.id)
        #expect(github.states == [.deployFailed, .live])
    }

    /// A misspelled name must not read as "production is unchanged".
    @Test func aDeployJobTheRunDoesntHaveIsNoFailure() async throws {
        let github = try await looked {
            var run = $0.deployRun(passed, build: "failure", conclusion: "failure")
            run.jobs[1].name = "Deploy to prod"
            $0.runs = [run]
        }
        #expect(github.watch.state == .cantTell)
        #expect(github.watch.reason == .noDeployJob)
        #expect(github.watch.detail.contains("Deploy to prod"))
    }

    @Test func aKnownRedJobDoesntMakeASkippedDeployAFailure() async throws {
        let github = try await looked { $0.runs = [$0.deployRun(skipped, smoke: "failure", conclusion: "failure")] }
        #expect(github.watch.reason == .deploySkipped)
    }

    @Test func aDeploySkippedWithNothingRedIsNoFailure() async throws {
        let github = try await looked { $0.runs = [$0.deployRun(skipped)] }
        #expect(github.watch.reason == .deploySkipped)
    }
}

@Suite("ReleaseWatch: can't tell yet (crow#2016)")
struct ReleaseWatchCantTellTests {
    @Test func gitHubUnreachableIsNoFailureAndPasses() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(going, done: false)]
        let watcher = github.watcher()
        await watcher.look(github.id)
        github.offline = true
        await watcher.look(github.id)
        await watcher.look(github.id)
        #expect(github.watch.state == .running, "one lost request says nothing")
        await watcher.look(github.id)
        #expect(github.watch.state == .cantTell)
        #expect(github.watch.reason == .githubUnreachable)
        #expect(github.watch.problem?.contains("error connecting") == true)
        // However long it lasts.
        github.wait(minutes: 60 * 24 * 3)
        await watcher.look(github.id)
        #expect(github.watch.state == .cantTell)

        github.offline = false
        github.runs = [github.deployRun(passed)]
        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        await watcher.look(github.id)
        #expect(github.states == [.running, .cantTell, .live])
        #expect(github.watch.problem == nil)
    }

    @Test func aPlanStaysAPlanWhileGitHubIsUnreachable() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.offline = true
        let watcher = github.watcher()
        for _ in 0..<4 { await watcher.look(github.id) }
        #expect(github.states == [.planned])
        #expect(github.watch.problem != nil)
    }

    @Test func aRunThatNeverStarts() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        let watcher = github.watcher()
        await watcher.look(github.id)
        github.wait(minutes: 9)
        await watcher.look(github.id)
        #expect(github.watch.state == .tagged)
        github.wait(minutes: 60 * 24)
        await watcher.look(github.id)
        #expect(github.watch.state == .cantTell)
        #expect(github.watch.reason == .runNotStarted)
    }

    @Test func aRunFarOverItsUsualTime() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        var earlier = github.deployRun(passed)
        (earlier.id, earlier.tag, earlier.commit, earlier.minutes) = (600, "v0.5.9", Fixture.other, 40)
        github.runs = [github.deployRun(going, done: false), earlier]
        let watcher = github.watcher()
        await watcher.look(github.id)
        #expect(github.record.run?.longestRecent == 2400)
        let started = github.runs[0].started
        github.now = started.addingTimeInterval(79 * 60)
        await watcher.look(github.id)
        #expect(github.watch.state == .running)
        github.now = started.addingTimeInterval(81 * 60)
        await watcher.look(github.id)
        #expect(github.watch.state == .cantTell)
        #expect(github.watch.reason == .runOverdue)
        #expect(github.watch.detail.contains("40 min"))
        // It ends after all.
        github.runs[0] = github.deployRun((status: "completed", conclusion: "failure", ran: true), conclusion: "failure")
        await watcher.look(github.id)
        #expect(github.watch.state == .deployFailed)
    }

    @Test func aRecipeWithNoLiveCheckOrNoRecipe() async throws {
        let github = Fixture()
        try github.plan(nil)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(passed)]
        let watcher = github.watcher()
        await watcher.look(github.id)
        #expect(github.watch.reason == .noRecipe)

        try github.setRecipe(#"{"tag_starts":[{"workflow":"deploy.yml","does":"Deploys"}],"lane":"acme-prod","#
            + #""deploy":{"kind":"github_job","workflow":"deploy.yml","job":"Deploy to production"}}"#)
        await watcher.recipeChanged("acme/api")
        await watcher.tick()
        #expect(github.watch.reason == .noLiveCheck)
        #expect(github.watch.recipeVersion == 1)
        #expect(github.record.live == nil)
        #expect(await watcher.nextLook == nil, "only a person can go on from here")
    }
}

@Suite("ReleaseWatch: publish (crow#2016)")
struct ReleaseWatchPublishTests {
    private func looked(_ recipe: String = Fixture.publishRecipe, _ change: (Fixture) -> Void) async throws -> Fixture {
        let github = Fixture()
        try github.plan(recipe)
        github.tag = Fixture.planned
        change(github)
        await github.watcher().look(github.id)
        return github
    }

    private func run(_ github: Fixture, _ conclusion: String?, done: Bool = true) -> Fixture.Run {
        .init(id: 700, status: done ? "completed" : "in_progress", conclusion: conclusion, started: github.now,
              jobs: [.init(name: "Release", status: done ? "completed" : "in_progress", conclusion: conclusion)])
    }

    @Test func publishedWithItsFiles() async throws {
        let github = try await looked { $0.runs = [run($0, "success")]; $0.files = Fixture.published + ["extra.txt"] }
        #expect(github.watch.state == .published)
        #expect(github.watch.ended)
        #expect(github.record.live != nil)
        #expect(github.record.run?.id == 700)
    }

    @Test func notWhileTheRunIsStillUploading() async throws {
        let github = try await looked { $0.runs = [run($0, nil, done: false)]; $0.files = ["api-0.6.0.zip"] }
        #expect(github.watch.state == .running)
    }

    @Test func aRedRunWithNoReleaseFailed() async throws {
        let github = try await looked { $0.runs = [run($0, "failure")] }
        #expect(github.watch.state == .publishFailed)
        #expect(github.watch.detail.contains("no GitHub release") && github.watch.detail.contains("'Release'"))
        #expect(github.record.live == nil)
    }

    @Test func aRedRunThatPublishedEverythingHasAFailedCheck() async throws {
        let github = try await looked { $0.runs = [run($0, "failure")]; $0.files = Fixture.published }
        #expect(github.watch.state == .publishedWithFailedCheck)
    }

    /// A green run can leave a draft for a person to publish.
    @Test func aDraftOrAMissingFileAfterAGreenRunIsNoFailure() async throws {
        let draft = try await looked { $0.runs = [run($0, "success")]; $0.files = Fixture.published; $0.draft = true }
        #expect(draft.watch.reason == .notPublished)
        let missing = try await looked { $0.runs = [run($0, "success")]; $0.files = ["api-0.6.0.zip"] }
        #expect(missing.watch.reason == .notPublished)
        #expect(missing.watch.detail.contains("api-v0.6.0.txt"))
    }

    private static let publishKnownRed = Fixture.publishRecipe.replacingOccurrences(of: "\"publish\"", with:
        "\"known_red\": [{\"workflow\": \"deploy.yml\", \"job\": \"Smoke test\", \"why\": \"Needs a VPN\"}], \"publish\"")

    /// The run is red only through that job, so the outcome is the same as
    /// when it is green.
    @Test(arguments: ["success", "failure"])
    func aKnownRedJobDoesntChangeTheOutcome(smoke: String) async throws {
        func with(_ files: [String]?) async throws -> Fixture {
            try await looked(Self.publishKnownRed) {
                var run = run($0, smoke)
                run.jobs = [.init(name: "Release", conclusion: "success"), .init(name: "Smoke test", conclusion: smoke)]
                $0.runs = [run]
                $0.files = files
            }
        }
        #expect(try await with(nil).watch.reason == .notPublished)
        #expect(try await with(Fixture.published).watch.state == .published)
    }

    @Test func aKnownRedJobDoesntHideAnotherFailure() async throws {
        let github = try await looked(Self.publishKnownRed) {
            var run = run($0, "failure")
            run.jobs.append(.init(name: "Smoke test", conclusion: "failure"))
            $0.runs = [run]
        }
        #expect(github.watch.state == .publishFailed)
    }

    @Test(arguments: ["skipped", "neutral", "stale"])
    func aRunThatEndedWithNothingRedIsNoFailure(conclusion: String) async throws {
        let github = try await looked { $0.runs = [run($0, conclusion)] }
        #expect(github.watch.reason == .notPublished)
    }

    @Test func eachWorkflowIsMeasuredAgainstItsOwnRuns() async throws {
        let recipe = Fixture.publishRecipe.replacingOccurrences(of: "\"tag_starts\": [", with:
            "\"tag_starts\": [{\"workflow\": \"slow.yml\", \"does\": \"Builds\"},")
        let github = try await looked(recipe) {
            var slow = run($0, nil, done: false), slowBefore = run($0, "success"), before = run($0, "success")
            (slow.id, slow.workflow) = (701, "slow.yml")
            (slowBefore.id, slowBefore.workflow, slowBefore.tag, slowBefore.commit, slowBefore.minutes) =
                (601, "slow.yml", "v0.5.9", Fixture.other, 120)
            (before.id, before.tag, before.commit, before.minutes) = (600, "v0.5.9", Fixture.other, 10)
            $0.runs = [run($0, "success"), slow, slowBefore, before]
        }
        github.wait(minutes: 200)
        await github.watcher().look(github.id)
        #expect(github.watch.state == .running)
        github.wait(minutes: 45)
        await github.watcher().look(github.id)
        #expect(github.watch.reason == .runOverdue)
        #expect(github.watch.detail.contains("slow.yml") && github.watch.detail.contains("2 h 0 min"))
    }

    @Test func aTagThatStartsNothing() async throws {
        let github = try await looked(#"{"tag_starts": []}"#) { _ in }
        #expect(github.watch.state == .nothingToDeploy)
        #expect(github.watch.detail.hasPrefix("Nothing to deploy"))
        #expect(github.record.live != nil, "a release that waits for this one may go on")
    }

    /// Deployed by hand, or by a service that watches the tags.
    @Test func aTagThatStartsNothingIsLiveOnceTheChecksSaySo() async throws {
        let github = Fixture()
        try github.plan(
            #"{"tag_starts": [], "live": [{"kind": "version_url", "url": "\#(Fixture.versionURL)", "field": "build.version"}]}"#,
            allow: false)
        let next = try ReleaseID("acme/app@v3.1.0")
        try github.store.transaction { store in
            try store.save(ReleaseRecord(
                id: next, commit: Fixture.other, createdAt: github.now, since: "v3.0.0", sinceCommit: Fixture.other,
                changes: []))
        }
        let watcher = github.watcher(), service = github.service(watcher)
        _ = try service.order(["release": .string(next.description), "after": .string("acme/api@v0.6.0")])
        func blockers() throws -> Int { try service.get(["release": .string(next.description)]).release.list("blockers").count }

        github.tag = Fixture.planned
        await watcher.look(github.id)
        #expect(github.watch.reason == .urlNotAllowed)
        #expect(github.urlReads.isEmpty)

        _ = try await service.allowURL([
            "repo": .string("acme/api"), "url": .string(Fixture.versionURL), "allowed": .bool(true),
        ])
        await watcher.tick()
        #expect(github.watch.state == .cantTell && github.watch.reason == .notSeenLive)
        #expect(github.watch.detail.contains("still answers 0.5.9"))
        #expect(github.record.live == nil && !github.watch.ended)
        #expect(try blockers() == 1)

        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        github.wait(minutes: 1)
        await watcher.tick()
        #expect(github.watch.state == .live && github.watch.ended)
        #expect(try blockers() == 0)
    }
}

@Suite("ReleaseWatch: the version URL (crow#2016)")
struct ReleaseWatchVersionURLTests {
    @Test func itIsReadOnlyOnceTheOperatorAllowedIt() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe, allow: false)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(passed)]
        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        let watcher = github.watcher()
        await watcher.look(github.id)
        #expect(github.urlReads.isEmpty)
        #expect(github.watch.reason == .urlNotAllowed)
        #expect(await watcher.nextLook == nil)

        let service = github.service(watcher)
        let params: [String: JSONValue] = [
            "repo": .string("acme/api"), "url": .string(Fixture.versionURL), "allowed": .bool(true),
        ]
        let listed = try await service.allowURL(params)
        #expect(listed.list("urls").first?["allowed"] == .bool(true))
        await watcher.tick()
        #expect(github.urlReads == [Fixture.versionURL])
        #expect(github.watch.state == .live)
    }

    @Test func anotherAddressInTheRecipeNeedsItsOwnYes() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        try github.setRecipe(Fixture.deployRecipe.replacingOccurrences(of: "api.example.com", with: "evil.example.net"))
        github.tag = Fixture.planned
        github.runs = [github.deployRun(passed)]
        let watcher = github.watcher()
        await watcher.look(github.id)
        #expect(github.urlReads.isEmpty)
        #expect(github.watch.reason == .urlNotAllowed)

        let service = github.service(watcher)
        let rows = try service.urls([:]).list("urls")
        #expect(rows.map { $0["in_recipe"] } == [.bool(true), .bool(false)])
        // Only what a recipe names can be allowed.
        let words = await refusal {
            _ = try await service.allowURL([
                "repo": .string("acme/api"), "url": .string("https://x.example.com/"), "allowed": .bool(true),
            ])
        }
        #expect(words.contains("no version URL"))
    }

    @Test func aDamagedListAllowsNothing() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        try Data("{".utf8).write(to: github.store.allowedURLsURL("acme/api"))
        github.tag = Fixture.planned
        github.runs = [github.deployRun(passed)]
        await github.watcher().look(github.id)
        #expect(github.urlReads.isEmpty)
        #expect(try github.service(github.watcher()).urls([:]).list("unreadable").count == 1)
    }

    @Test func aRedirectIsFollowedOnlyToTheSameServer() {
        func follows(_ to: String) -> Bool {
            ReleaseVersionURL.mayFollow(from: URL(string: "https://api.example.com/version"), to: URL(string: to))
        }
        #expect(follows("https://api.example.com/v2/version"))
        #expect(follows("https://API.example.com:443/version"))
        #expect(!follows("https://login.example.com/"))
        #expect(!follows("http://api.example.com/version"))
        #expect(!follows("https://api.example.com:8443/version"))
        #expect(!follows("https://me:pw@api.example.com/version"))
    }

    @Test func theRequestIsAPlainGET() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReleaseVersionServer.self]
        let ok = await ReleaseVersionURL.read("https://plain.example.com/version", configuration: configuration)
        #expect(try ok.get() == "GET  none")
        let away = await ReleaseVersionURL.read("https://away.example.com/version", configuration: configuration)
        #expect(throws: ReleaseError.self) { try away.get() }
        #expect(ReleaseVersionServer.asked.filter { $0.contains("login") }.isEmpty)
        let broken = await ReleaseVersionURL.read("https://broken.example.com/version", configuration: configuration)
        #expect(broken == .failure(ReleaseError("it answered with HTTP 503")))
        let long = await ReleaseVersionURL.read("https://long.example.com/version", configuration: configuration)
        #expect(throws: ReleaseError.self) { try long.get() }
    }

    @Test(arguments: [
        ("0.6.0", true), ("v0.6.0\n", true), ("api v0.6.0 (4f2c91a)", true), ("Version 0.6.0.", true),
        ("0.6.0-rc.1", false), ("10.6.0", false), ("0.6.01", false), ("0.6.0.1", false), ("0.5.9", false), ("", false),
    ])
    func aVersionInPlainTextHasToBeThisOne(text: String, matches: Bool) {
        #expect((ReleaseVersionURL.says(text, field: nil, reports: .version, record: Fixture.sample) == .this) == matches)
    }

    /// A tag can have a prefix, which a server needn't know (crow#2015).
    @Test(arguments: [
        ("web-v1.0", "1.0", true), ("web-v1.0", "v1.0", true), ("web-v1.0", "web-v1.0", true),
        ("web-v1.0", "api-v1.0", false), ("web-v1.0", "1.0.1", false), ("web-v1.0", "11.0", false),
        ("web2-v1.0", "1.0", true), ("web2-v1.0", "2-v1.0", false), ("web-1.0", "1.0", true), ("rel1.0", "1.0", true),
        ("v0.6.0-rc.1", "0.6.0-rc.1", true), ("v0.6.0-rc.1", "0.6.0", false), ("1.0", "v1.0", true),
    ])
    func aTagsPrefixIsNotPartOfItsVersion(tag: String, answer: String, matches: Bool) throws {
        var record = Fixture.sample
        record.version = tag
        let field = ReleaseVersionURL.says("{\"v\":\"\(answer)\"}", field: "v", reports: .version, record: record)
        #expect((field == .this) == matches)
        let text = ReleaseVersionURL.says("running \(answer).", field: nil, reports: .version, record: record)
        #expect((text == .this) == matches)
    }

    @Test func aFieldOrACommitIsReadToo() {
        func says(_ text: String, _ field: String?, _ reports: ReleaseCheck.Reports) -> ReleaseVersionURL.Says {
            ReleaseVersionURL.says(text, field: field, reports: reports, record: Fixture.sample)
        }
        #expect(says(#"{"apps":[{"v":"0.6.0"}]}"#, "apps.0.v", .version) == .this)
        #expect(says(#"{"v":"0.6.0-rc.1"}"#, "v", .version) == .other("0.6.0-rc.1"))
        #expect(says(#"{"v":"0.6.0"}"#, "version", .version) == .other(nil))
        #expect(says(#"{"sha":"aaaaaaaa"}"#, "sha", .commit) == .this)
        #expect(says(#"{"sha":"aaaa"}"#, "sha", .commit) == .other("aaaa"))
        #expect(says("built from aaaaaaaaaaaa", nil, .commit) == .this)
        #expect(says("built from bbbbbbbbbbbb", nil, .commit) == .other("built from bbbbbbbbbbbb"))
    }
}

extension ReleaseWatchFixture {
    static let sample = ReleaseRecord(
        id: try! ReleaseID("acme/api@v0.6.0"), commit: planned, createdAt: .distantPast, since: "v0.5.9",
        sinceCommit: other, changes: [])
}

/// Answers `https` requests of the version URL tests, by host.
private final class ReleaseVersionServer: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _asked: [String] = []
    static var asked: [String] { lock.withLock { _asked } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        Self.lock.withLock { Self._asked.append(url.absoluteString) }
        func answer(_ status: Int, _ body: String = "") {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        switch url.host {
        case "away.example.com":
            let to = URLRequest(url: URL(string: "https://login.example.com/")!)
            let response = HTTPURLResponse(
                url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": "https://login.example.com/"])!
            client?.urlProtocol(self, wasRedirectedTo: to, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case "broken.example.com": answer(503)
        case "long.example.com": answer(200, String(repeating: "x", count: ReleaseVersionURL.maxBytes + 1))
        default:
            let secrets = ["Authorization", "Cookie"].compactMap { request.value(forHTTPHeaderField: $0) }.joined()
            answer(200, "\(request.httpMethod ?? "") \(secrets) \(request.httpBody == nil ? "none" : "a body")")
        }
    }
}

@Suite("ReleaseWatch: following (crow#2016)")
struct ReleaseWatchFollowTests {
    @Test func aRestartInTheMiddlePicksUpWhereItWas() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        let first = github.watcher()
        await first.load()
        await first.tick()
        github.wait(minutes: 1)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(going, done: false)]
        await first.tick()
        let before = github.watch
        #expect(before.history.map(\.state) == [.planned, .running])

        // crowd was off while the deploy finished.
        github.wait(minutes: 45)
        github.runs = [github.deployRun(passed)]
        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        let second = github.watcher()
        await second.load()
        await second.tick()
        #expect(github.states == [.planned, .running, .live])
        #expect(github.watch.history.prefix(2) == before.history.prefix(2))
        #expect(github.watch.tag == before.tag)
        #expect(github.watch.history.last?.at == github.now)
    }

    /// The time limits count what Crow could have seen, not time it was off.
    @Test func aLongStopDoesntEndARelease() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(going, done: false)]
        await github.watcher().look(github.id)

        github.wait(minutes: 60 * 24 * 8)
        let still = github.watcher()
        await still.load()
        await still.tick()
        #expect(github.watch.reason == .runOverdue)
        #expect(await still.nextLook != nil)

        github.runs = [github.deployRun(passed)]
        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        github.wait(minutes: 60 * 24 * 8)
        let restarted = github.watcher()
        await restarted.load()
        await restarted.tick()
        #expect(github.watch.state == .live)
    }

    /// One that waited long enough while Crow was looking stays ended.
    @Test func aRestartDoesntFollowAPlanNobodyTaggedAgain() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        let watcher = github.watcher()
        await watcher.look(github.id)
        github.wait(minutes: 60 * 24 * 31)
        await watcher.look(github.id)
        #expect(github.watch.ended && github.watch.state == .planned)
        let asked = github.calls.count
        let restarted = github.watcher()
        await restarted.load()
        await restarted.tick()
        #expect(github.calls.count == asked)
        await restarted.planned(github.id)
        #expect(!github.watch.ended)
    }

    /// The look under way read the list before the operator's yes.
    @Test func aYesDuringALookIsNotLost() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe, allow: false)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(passed)]
        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        let watcher = github.watcher(), service = github.service(watcher)
        github.beforeAnswer = { path in
            guard path.hasSuffix("/jobs") else { return }
            github.beforeAnswer = nil
            _ = try? await service.allowURL([
                "repo": .string("acme/api"), "url": .string(Fixture.versionURL), "allowed": .bool(true),
            ])
        }
        await watcher.look(github.id)
        #expect(github.watch.reason == .urlNotAllowed)
        #expect(await watcher.nextLook == github.now)
        await watcher.tick()
        #expect(github.watch.state == .live)
        #expect(await watcher.nextLook == nil)
    }

    /// What a wrong recipe called live isn't live under the right one.
    @Test func aCorrectedRecipeLooksForItselfWhatIsLive() async throws {
        let github = Fixture()
        try github.plan(#"{"tag_starts": []}"#)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(passed)]
        let watcher = github.watcher()
        await watcher.look(github.id)
        #expect(github.record.live?.recipeVersion == 1)

        try github.setRecipe(Fixture.deployRecipe)
        await watcher.recipeChanged("acme/api")
        await watcher.tick()
        #expect(github.urlReads.count == 1)
        #expect(github.watch.reason == .notSeenLive)
        #expect(github.record.live == nil, "a release that waits for this one must wait again")

        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        await watcher.look(github.id)
        #expect(github.watch.state == .live)
        #expect(github.record.live?.recipeVersion == 2)
    }

    /// A new known red job says nothing about what is live, and by now the
    /// address may answer with the next version.
    @Test func anotherChangeToTheRecipeKeepsWhatWasSeenLive() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(passed)]
        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        let watcher = github.watcher()
        await watcher.look(github.id)
        let live = github.record.live
        try github.setRecipe(Fixture.deployRecipe.replacingOccurrences(of: "Needs a VPN", with: "Needs the VPN"))
        github.version = .success(#"{"build":{"version":"0.7.0"}}"#)
        await watcher.recipeChanged("acme/api")
        #expect(await watcher.nextLook == nil)
        _ = try await watcher.watch(github.id)
        #expect(github.watch.state == .live)
        #expect(github.record.live == live)
    }

    /// v0.6.0 went live and is still followed for its failed check. An hour
    /// later v0.7.0 is live, so the address can't answer for v0.6.0 any more.
    @Test func aReplacedReleaseStaysLiveWhenTheRecipeChanges() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        var run = github.deployRun(passed, conclusion: "failure")
        run.jobs.append(.init(name: "Integration", conclusion: "failure"))
        github.runs = [run]
        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        let watcher = github.watcher()
        await watcher.look(github.id)
        let live = github.record.live
        #expect(github.watch.state == .liveWithFailedCheck && live != nil)

        github.wait(minutes: 60)
        let next = try github.anotherRelease("v0.7.0", state: .live)
        github.version = .success(#"{"build":{"version":"0.7.0"}}"#)
        try github.setRecipe(Fixture.deployRecipe.replacingOccurrences(of: "\"live\": [", with:
            "\"live\": [{\"kind\": \"github_job\", \"workflow\": \"deploy.yml\", \"job\": \"Build\"},"))
        await watcher.recipeChanged("acme/api")
        await watcher.look(github.id)
        #expect(github.watch.state == .liveWithFailedCheck)
        #expect(github.record.live == live)
        // Also while v0.7.0's own `live` is in doubt, and when someone asks.
        try github.store.transaction { store in
            var record = try store.record(next)!
            record.live = nil
            try store.save(record)
        }
        _ = try await watcher.watch(github.id)
        #expect(github.record.live == live)
    }

    /// Only the newest can be told from an address, so the rest aren't polled.
    @Test func aRecipeChangeDoesntReviveAReplacedRelease() async throws {
        let github = Fixture()
        let noLive = #"{"tag_starts":[{"workflow":"deploy.yml","does":"Deploys"}],"lane":"acme-prod","#
            + #""deploy":{"kind":"github_job","workflow":"deploy.yml","job":"Deploy to production"}}"#
        try github.plan(noLive)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(passed)]
        let watcher = github.watcher()
        await watcher.look(github.id)
        #expect(github.watch.reason == .noLiveCheck && github.watch.ended)

        github.wait(minutes: 60)
        // One that never reached the deploy replaced nothing.
        let next = try github.anotherRelease("v0.7.0", state: .failedBeforeDeploy)
        try github.setRecipe(Fixture.deployRecipe)
        await watcher.recipeChanged("acme/api")
        #expect(!github.watch.ended)
        await watcher.look(github.id)
        #expect(github.watch.reason == .notSeenLive)

        try github.store.transaction { store in
            var record = try store.record(github.id)!
            record.watch?.ended = true
            try store.save(record)
            var later = try store.record(next)!
            later.watch?.move(to: .live, detail: "", at: github.now)
            try store.save(later)
        }
        let restarted = github.watcher()
        await restarted.recipeChanged("acme/api")
        #expect(github.watch.ended)
        #expect(await restarted.nextLook == nil)
    }

    /// The recipe changed while v0.6.0 ran, so v0.5.9 was left alone. Then
    /// v0.6.0 failed before its deploy, and v0.5.9 is what runs after all.
    @Test(arguments: [ReleaseWatch.State.cantTell, .live])
    func aReleaseIsLookedAtAgainWhenTheNextOneCameToNothing(state: ReleaseWatch.State) async throws {
        let github = Fixture()
        try github.plan(#"{"tag_starts": []}"#)
        let older = try github.anotherRelease("v0.5.9", state: state)
        func olderEnded() throws -> Bool? { try github.store.transaction { try $0.record(older)?.watch?.ended } }

        github.wait(minutes: 60)
        try github.setRecipe(Fixture.deployRecipe)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(going, done: false)]
        let watcher = github.watcher()
        await watcher.look(github.id)
        #expect(github.watch.state == .running)
        await watcher.recipeChanged("acme/api")
        #expect(try olderEnded() == true)

        github.wait(minutes: 1)
        github.runs = [github.deployRun(skipped, build: "failure", conclusion: "failure")]
        await watcher.look(github.id)
        #expect(github.watch.state == .failedBeforeDeploy)
        #expect(try olderEnded() == false)
        #expect(await watcher.nextLook == github.now)
    }

    /// GitHub is unreachable and the record can't be written: it isn't due
    /// again at once.
    @Test func aRecordThatCantBeWrittenIsntLookedAtInALoop() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(going, done: false)]
        let watcher = github.watcher()
        await watcher.look(github.id)
        github.offline = true
        let folder = github.store.recordURL(github.id).deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        for _ in 0..<4 {
            github.wait(minutes: 1)
            await watcher.tick()
            #expect(try #require(await watcher.nextLook) > github.now)
        }
        #expect(github.watch.state == .running)
    }

    @Test func aLookThatSawNothingNewWritesNothing() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(going, done: false)]
        let watcher = github.watcher()
        await watcher.look(github.id)
        let before = github.record
        github.wait(minutes: 1)
        await watcher.look(github.id)
        #expect(github.record == before)
    }

    @Test func nothingIsAskedOnceNoReleaseIsUnderWay() async throws {
        let github = Fixture()
        let watcher = github.watcher()
        await watcher.load()
        await watcher.tick()
        #expect(github.calls.isEmpty)
        #expect(await watcher.nextLook == nil)

        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(passed)]
        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        await watcher.planned(github.id)
        await watcher.tick()
        #expect(github.watch.state == .live)
        let asked = github.calls.count
        #expect(await watcher.nextLook == nil)
        github.wait(minutes: 60)
        await watcher.tick()
        let restarted = github.watcher()
        await restarted.load()
        await restarted.tick()
        #expect(github.calls.count == asked)
    }

    @Test func aStartedWatcherLooksByItself() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        let watcher = github.watcher()
        await watcher.start()
        for _ in 0..<200 where github.record.watch == nil { try await Task.sleep(for: .milliseconds(100)) }
        #expect(github.record.watch?.state == .planned)
        await watcher.stop()
    }

    @Test func itLooksLessOftenAndThenStops() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        await github.watcher().look(github.id)
        let timing = ReleaseWatcher.Timing(), record = github.record, day = 86_400.0
        func wait(_ days: Double) -> TimeInterval? {
            let at = record.plannedAt.addingTimeInterval(days * day)
            return timing.next(record, after: at)?.timeIntervalSince(at)
        }
        #expect(wait(0) == 60)
        #expect(wait(2) == 600)
        #expect(wait(31) == nil)
    }

    @Test func askingFollowsAReleaseThatHadEnded() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(skipped)]
        let watcher = github.watcher()
        await watcher.look(github.id)
        #expect(github.watch.ended)
        github.wait(minutes: 60 * 24 * 10)
        github.runs = [github.deployRun(going, done: false)]
        let shown = try await github.service(watcher).watch(["release": .string("acme/api@v0.6.0")])
        #expect(shown.release["watch"]?.objectValue?["state"] == .string("running"))
        #expect(shown.release["watching"] == .bool(true))
        #expect(await watcher.nextLook != nil)
    }

    @Test func aHoldSetDuringALookIsKept() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        let watcher = github.watcher()
        _ = try github.service(watcher).hold(["release": .string("acme/api@v0.6.0"), "reason": .string("wait")])
        await watcher.look(github.id)
        #expect(github.record.openHolds.count == 1)
    }

    @Test func aReleaseThatWaitsIsFreeOnceTheOtherIsLive() async throws {
        let github = Fixture()
        try github.plan(#"{"tag_starts": []}"#)
        let next = try ReleaseID("acme/app@v3.1.0")
        try github.store.transaction { store in
            try store.save(ReleaseRecord(
                id: next, commit: Fixture.other, createdAt: github.now, since: "v3.0.0", sinceCommit: Fixture.other,
                changes: []))
        }
        let service = github.service(github.watcher())
        let waits = try service.order(["release": .string(next.description), "after": .string("acme/api@v0.6.0")])
        #expect(waits.release.list("blockers").count == 1)
        github.tag = Fixture.planned
        await github.watcher().look(github.id)
        #expect(try service.get(["release": .string(next.description)]).release.list("blockers").isEmpty)
    }

    // MARK: Reads after the plan

    @Test func aCheckAddedAfterThePlanIsNoted() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe)
        let watcher = github.watcher()
        await watcher.look(github.id)
        #expect(github.record.reads?.map(\.addedAfterPlan) == [false])

        let service = github.service(watcher)
        let check: [String: JSONValue] = [
            "release": .string("acme/api@v0.6.0"), "check": .string("aws ecs describe-services"),
        ]
        _ = try service.addRead(check)
        _ = try service.addRead(check)
        try github.setRecipe(Fixture.deployRecipe.replacingOccurrences(of: "\"live\": [", with:
            "\"live\": [{\"kind\": \"github_job\", \"workflow\": \"deploy.yml\", \"job\": \"Verify\"},"))
        await watcher.look(github.id)
        let reads = try #require(github.record.reads)
        #expect(reads.map(\.id) == ["r1", "r2", "r3"])
        #expect(reads.map(\.addedAfterPlan) == [false, true, true])
        #expect(reads.map(\.fromRecipe) == [true, false, true])
    }

    // MARK: Only reads

    /// Every fixture refuses a call that isn't a `GET`. This one walks a
    /// release through all of its calls, and looks at the real command line.
    @Test func nothingIsWrittenToGitHub() async throws {
        let github = Fixture()
        try github.plan(Fixture.deployRecipe.replacingOccurrences(of: "\"live\": [", with:
            "\"live\": [{\"kind\": \"release_files\", \"files\": [\"api-{version}.zip\"]},"))
        github.annotated = true
        github.files = Fixture.published
        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        var earlier = github.deployRun(passed)
        (earlier.id, earlier.tag, earlier.commit) = (600, "v0.5.9", Fixture.other)
        let watcher = github.watcher()
        await watcher.look(github.id)
        github.tag = Fixture.planned
        github.runs = [github.deployRun(going, done: false), earlier]
        await watcher.look(github.id)
        github.runs[0] = github.deployRun((status: "completed", conclusion: "failure", ran: true), conclusion: "failure")
        await watcher.look(github.id)
        github.runs[0] = github.deployRun(passed)
        await watcher.look(github.id)
        #expect(github.states == [.planned, .running, .deployFailed, .live])
        #expect(github.calls.count > 15)
        for call in github.calls { #expect(Array(call.prefix(3)) == ["api", "--method", "GET"]) }
    }
}
