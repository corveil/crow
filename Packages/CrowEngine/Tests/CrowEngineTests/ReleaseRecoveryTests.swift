import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

private typealias Fixture = ReleaseWatchFixture
private let passed = (status: "completed", conclusion: "success" as String?, ran: true)
private let failed = (status: "completed", conclusion: "failure" as String?, ran: true)
private let skipped = (status: "completed", conclusion: "skipped" as String?, ran: false)
private let going = (status: "in_progress", conclusion: nil as String?, ran: true)
private let waiting = (status: "waiting", conclusion: nil as String?, ran: false)
private let release: JSONValue = "acme/api@v0.6.0"
private let rerunPath = "repos/acme/api/actions/runs/700/rerun-failed-jobs"
private let cancelPath = "repos/acme/api/actions/runs/700/cancel"
private let session = "5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21"

/// A tagged release with the trial on. GitHub is ``ReleaseWatchFixture``, which
/// fails the test when it is asked to do something the test didn't allow.
private final class Scene: @unchecked Sendable {
    let github = Fixture()
    private(set) var watcher: ReleaseWatcher
    private(set) var runner: ReleaseRunner
    private(set) var service: ReleaseRPC
    private let lock = NSLock()
    private var _on = true
    var on: Bool { get { lock.withLock { _on } } set { lock.withLock { _on = newValue } } }

    init(_ runs: ((Fixture) -> [Fixture.Run])? = nil, recipe: String = Fixture.deployRecipe, version: String = "0.5.9") async throws {
        try github.plan(recipe)
        github.version = .success(#"{"build":{"version":"\#(version)"}}"#)
        watcher = github.watcher(handsOn: true)
        runner = github.runner(watcher)
        service = github.service(watcher, runner: runner, approving: true)
        restart()
        try change { $0.session = session }
        guard let runs else { return }
        github.tag = Fixture.planned
        await look()
        github.runs = runs(github)
        github.wait(minutes: 11)
        await look()
    }

    /// New ones on the same files: a restarted crowd.
    func restart() {
        watcher = github.watcher(handsOn: true)
        runner = github.runner(watcher) { [weak self] in self?.on ?? false }
        service = ReleaseRPC(
            store: github.store, planner: ReleasePlanner(io: .init(clone: { _ in nil }, git: { _, _ in "" }, gh: { _ in "" })),
            watcher: watcher, runner: runner, approving: { [weak self] in self?.on ?? false }, now: { [github] in github.now })
    }

    func look(minutes: Double = 0) async {
        github.wait(minutes: minutes)
        await watcher.look(github.id)
    }

    func change(_ version: String = "v0.6.0", _ change: (inout ReleaseRecord) -> Void) throws {
        try github.store.transaction { store in
            var record = try store.record(ReleaseID(repo: "acme/api", version: version))!
            change(&record)
            try store.save(record)
        }
    }

    func record(_ version: String) throws -> ReleaseRecord {
        try github.store.transaction { try $0.record(ReleaseID(repo: "acme/api", version: version))! }
    }

    /// The run as attempt `attempt`, with the deploy job as given.
    func run(attempt: Int, _ deploy: (status: String, conclusion: String?, ran: Bool), done: Bool = true, conclusion: String? = "success") {
        var run = github.deployRun(deploy, done: done, conclusion: conclusion)
        run.attempt = attempt
        github.runs = [run]
    }

    var shown: [String: JSONValue] { try! service.get(["release": release]).release }
    var card: [String: JSONValue] { shown["card"]?.objectValue ?? [:] }
    var approvals: [String: JSONValue] { card["approvals"]?.objectValue ?? [:] }
    var headline: String { card["headline"]?.stringValue ?? "" }
    var production: String? { card["production"]?.stringValue }
    var waits: String? { card["waits_on_you"]?.objectValue?["text"]?.stringValue }
    var finished: Bool { card["finished"] == true }
    var report: String? { approvals["report"]?.stringValue }
    /// Of what recovers it: not the recipe, the reads and the like.
    var offers: [String] {
        approvals.list("offers").compactMap { $0["kind"]?.stringValue }.filter { ["rerun", "cancel_run", "rollback"].contains($0) }
    }
    var choices: [String] { approvals.list("choices").compactMap { $0["kind"]?.stringValue } }
    var told: [String] { github.record.messages?.map(\.text) ?? [] }
    func offer(_ kind: String) -> [String: JSONValue]? { approvals.list("offers").first { $0["kind"] == .string(kind) } }

    @discardableResult
    func approve(_ offer: [String: JSONValue]?) async throws -> [String: JSONValue] {
        let offer = try #require(offer)
        return try await service.approve(["release": release, "id": try #require(offer["id"]), "shown": try #require(offer["shown"])])
    }
    @discardableResult
    func approve(_ kind: String) async throws -> [String: JSONValue] { try await approve(offer(kind)) }

    @discardableResult
    func choose(_ kind: String) async throws -> [String: JSONValue] {
        let choice = try #require(approvals.list("choices").first { $0["kind"] == .string(kind) })
        return try await service.choose(["release": release, "id": try #require(choice["id"])])
    }

    func rollback(_ more: [String: JSONValue]) async throws { _ = try await service.rollback(more.merging(["release": release]) { $1 }) }

    /// The session writes commands, the operator approves them, and it says how it went.
    func rollBack(_ result: String = "done", note: String? = nil) async throws {
        try await rollback(["commands": .array(["./scripts/roll-back"])])
        try await approve("rollback")
        github.wait(minutes: 1)
        try await rollback(["result": .string(result)].merging(note.map { ["note": .string($0)] } ?? [:]) { $1 })
    }

    /// Crow pushed the tag just now, and it hasn't been seen.
    func pushed() throws {
        try change { record in
            var action = ReleaseAction(id: "a1", kind: ReleaseAction.tag, approval: "tag-1", startedAt: github.now)
            action.outcome = "pushed"
            action.finishedAt = github.now
            record.actions = [action]
            record.approvals = [ReleaseApproval(
                id: "tag-1", kind: .tag, by: "Sam Doe", at: github.now, commit: record.commit, recipeVersion: 1, items: [])]
        }
    }

    /// What the next release of the repo would wait for.
    func laneLocks() -> [String] {
        github.store.transaction { store in
            let next = ReleaseRecord(
                id: try! ReleaseID("acme/api@v0.7.0"), commit: Fixture.other, createdAt: github.now, since: "v0.6.0",
                sinceCommit: Fixture.other, changes: [])
            return ReleaseLane(store, now: github.now).locks(for: next).map(\.words)
        }
    }

    /// Why a release that is ordered after this one would wait.
    func waitsForIt() -> [String] {
        github.store.transaction { store in
            var next = ReleaseRecord(
                id: try! ReleaseID("acme/web@v2.0.0"), commit: Fixture.other, createdAt: github.now, since: "v1",
                sinceCommit: Fixture.other, changes: [])
            next.after = ["acme/api@v0.6.0"]
            return ReleaseRPC.waitsFor(next, in: store).map(\.why)
        }
    }

    /// Another release of the repo, only planned.
    func plan(_ version: String, changes: [ReleaseChange] = []) throws {
        try github.store.transaction { store in
            let id = try ReleaseID(repo: "acme/api", version: version)
            try store.save(ReleaseRecord(
                id: id, commit: Fixture.other, createdAt: github.now, since: "v0.5.9", sinceCommit: Fixture.other, changes: changes))
            try ReleaseHandOn.run(id, in: store, now: github.now)
        }
    }
}

private func deployFailed() async throws -> Scene { try await Scene { [$0.deployRun(failed, conclusion: "failure")] } }
private func failedBefore() async throws -> Scene {
    try await Scene { [$0.deployRun(skipped, build: "failure", conclusion: "failure")] }
}
private func running(_ deploy: (status: String, conclusion: String?, ran: Bool) = waiting) async throws -> Scene {
    try await Scene { [$0.deployRun(deploy, done: false)] }
}
private func live() async throws -> Scene { try await Scene({ [$0.deployRun(passed)] }, version: "0.6.0") }

@Suite("ReleaseRecovery: what a failure offers (crow#2019)")
struct ReleaseRecoveryOfferTests {
    @Test func aFailureBeforeTheDeploySaysProductionIsUnchanged() async throws {
        let scene = try await failedBefore()
        #expect(scene.headline == "It failed before the deploy. Production is unchanged")
        #expect(scene.production == "Unchanged")
        #expect(scene.offers == ["rerun"] && scene.choices == ["next_version"])
        #expect(scene.waits?.contains("Decide how to go on") == true)
    }

    @Test func aFailedDeploySaysWhatIsLiveNow() async throws {
        let scene = try await deployFailed()
        #expect(scene.headline == "The deploy failed")
        #expect(scene.production?.contains("0.5.9") == true)
        #expect(scene.offers == ["rerun"] && scene.choices == ["next_version", "rollback"])
    }

    /// Nothing can be read, so the last version Crow saw live is named.
    @Test func aFailedDeployThatCantBeReadNamesTheVersionBefore() async throws {
        let scene = try await Scene()
        let before = try scene.github.anotherRelease("v0.5.9", state: .live)
        scene.github.version = .failure(ReleaseError("no answer"))
        scene.github.wait(minutes: 5)
        scene.github.tag = Fixture.planned
        await scene.look()
        scene.github.runs = [scene.github.deployRun(failed, conclusion: "failure")]
        await scene.look(minutes: 11)
        #expect(scene.production == "Not known. \(before.version) was live before")
    }

    @Test func aFailureAfterTheDeployIsLiveWithAFailedCheck() async throws {
        let scene = try await Scene({ github in
            var run = github.deployRun(passed, conclusion: "failure")
            run.jobs.append(.init(name: "Upload the source maps", conclusion: "failure"))
            return [run]
        }, version: "0.6.0")
        #expect(scene.headline == "Live, with a failed check")
        #expect(scene.offers.isEmpty && scene.choices == ["look", "test"])
        #expect(scene.waits?.contains("Look into it, or go on to test") == true)

        try await scene.choose("look")
        #expect(scene.headline.contains("Being looked into") && scene.choices == ["test"])
        #expect(scene.told.last?.contains("look into the check") == true)
        try await scene.choose("test")
        #expect(scene.headline == "Live, with a failed check" && scene.choices == ["look"])
        #expect(scene.waits?.contains("Look into it") != true)
    }

    @Test func whatCrowCantTellOffersToWaitAndTheRun() async throws {
        let scene = try await Scene { [$0.deployRun(passed)] }
        #expect(scene.github.watch.reason == .notSeenLive)
        scene.github.wait(minutes: 20)
        #expect(scene.waits?.contains("doesn't show v0.6.0") == true)
        #expect(scene.choices == ["wait"] && scene.offers.isEmpty)
        #expect(scene.approvals["run_url"] == "https://github.com/acme/api/actions/runs/700")
        try await scene.choose("wait")
        #expect(scene.waits == nil && scene.choices.isEmpty)
        // It asks again after an hour.
        scene.github.wait(minutes: 61)
        #expect(scene.waits?.contains("doesn't show v0.6.0") == true && scene.choices == ["wait"])
    }

    @Test func aRunThatNeverStartedHasTheListOfRuns() async throws {
        let scene = try await Scene { _ in [] }
        #expect(scene.github.watch.reason == .runNotStarted)
        #expect(scene.approvals["run_url"] == "https://github.com/acme/api/actions")
    }

    @Test func aChoiceIsMadeOnceAndIsAboutThisFailure() async throws {
        let scene = try await deployFailed()
        let stale = try #require(scene.approvals.list("choices").first?["id"])
        try await scene.choose("next_version")
        #expect(scene.waits == nil && scene.finished)
        #expect(scene.headline == "The deploy failed. To be fixed in the next version")
        let again = try await scene.service.choose(["release": release, "id": stale])
        #expect(again["chosen"] == true)
        #expect(scene.github.record.choices?.count == 1)

        // Someone runs it again on GitHub, and it fails again.
        scene.run(attempt: 2, going, done: false)
        await scene.look(minutes: 5)
        #expect(scene.headline == "Deploying")
        scene.run(attempt: 2, failed, conclusion: "failure")
        await scene.look(minutes: 5)
        #expect(scene.waits?.contains("Decide how to go on") == true)
        let old = try await scene.service.choose(["release": release, "id": "next_version-1.1"])
        #expect(old["chosen"] == false && old["refused"]?.stringValue?.contains("no longer offers") == true)
    }

    /// Crow looks at a failed release for a day. `onPost` is nil, so asking
    /// GitHub for anything fails the test.
    @Test func crowDoesNothingByItself() async throws {
        for scene in [try await deployFailed(), try await failedBefore(), try await running()] {
            for _ in 0..<5 { await scene.look(minutes: 60) }
            scene.restart()
            await scene.runner.start()
            await scene.runner.idle()
            await scene.look()
            #expect(scene.github.posts.isEmpty && scene.github.record.actions.isEmpty)
        }
    }

    @Test func withTheTrialOffNothingOfItIsThere() async throws {
        let scene = try await deployFailed()
        scene.on = false
        #expect(scene.card["approvals"] == nil)
        #expect(await refusal { _ = try await scene.service.choose(["release": release, "id": "next_version-1.1"]) }.contains("trial"))
        #expect(await refusal { _ = try await scene.service.close(["release": release, "reason": "x"]) }.contains("trial"))
        #expect(await refusal { try await scene.rollback(["commands": .array(["x"])]) }.contains("trial"))
        #expect(scene.github.record.neededSchema < 3)
    }
}

@Suite("ReleaseRecovery: run again (crow#2019)")
struct ReleaseRecoveryRerunTests {
    @Test func itRunsTheFailedJobsOfTheSameRunOnce() async throws {
        let scene = try await deployFailed()
        scene.github.onPost = { _ in scene.run(attempt: 2, going, done: false) }
        let offer = scene.offer("rerun")
        #expect(offer?["shown"]?.objectValue?.strings("items").first == "Run the failed jobs of run 700 of deploy.yml, attempt 1 again")
        #expect(try await scene.approve(offer)["approved"] == true)
        let second = try await scene.approve(offer)
        #expect(second["approved"] == false && second["already"] == true)
        await scene.runner.idle()
        #expect(scene.github.posts == [rerunPath])
        let action = try #require(scene.github.record.actions.last)
        #expect(action.outcome == "started" && action.run == 700 && action.attempt == 1 && action.approval == "rerun-1")
        // The tag was pushed once, by whoever did. Nothing tags it again.
        #expect(scene.offer("tag") == nil)

        await scene.look()
        #expect(scene.headline == "Deploying" && scene.offers.isEmpty)
        scene.run(attempt: 2, passed)
        scene.github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        await scene.look(minutes: 5)
        #expect(scene.headline == "Live")
        #expect(scene.github.posts == [rerunPath])
    }

    @Test func untilGitHubShowsItItIsUnderWay() async throws {
        let scene = try await deployFailed()
        scene.github.onPost = { _ in }
        try await scene.approve("rerun")
        await scene.runner.idle()
        await scene.look()
        #expect(scene.headline == "Running the failed jobs again" && scene.waits == nil && !scene.finished)
        #expect(scene.offers.isEmpty && scene.choices.isEmpty)
        // GitHub took it, and nothing came of it: the operator is asked again.
        await scene.look(minutes: 11)
        #expect(scene.waits?.contains("Decide how to go on") == true)
        #expect(scene.offer("rerun")?["id"] == "rerun-2")
        #expect(scene.github.posts.count == 1)
    }

    /// GitHub took it, and can't be read since: that isn't the old failure.
    @Test func whileGitHubCantBeReadItMayBeRunningAgain() async throws {
        let scene = try await deployFailed()
        scene.github.onPost = { _ in scene.run(attempt: 2, going, done: false) }
        scene.github.beforeAnswer = { [github = scene.github] _ in if !github.posts.isEmpty { github.offline = true } }
        try await scene.approve("rerun")
        await scene.runner.idle()
        for _ in 0..<12 { await scene.look(minutes: 1) }
        #expect(scene.headline == "GitHub can't be read. Crow can't tell how it goes on" && scene.production == "Not known")
        #expect(scene.offers.isEmpty && scene.choices.isEmpty && scene.waits == nil && !scene.finished)
        #expect(scene.approvals["can_close"] == false)
        #expect(scene.laneLocks() == ["Waits for acme/api@v0.6.0: GitHub can't be read, so whether it is deploying isn't known"])

        scene.github.beforeAnswer = nil
        scene.github.offline = false
        await scene.look(minutes: 1)
        #expect(scene.headline == "Deploying" && scene.laneLocks() == ["Waits for acme/api@v0.6.0: it is deploying"])
        #expect(scene.github.posts.count == 1)
    }

    @Test func aRefusalByGitHubIsSaidAndCanBeTriedAgain() async throws {
        let scene = try await deployFailed()
        scene.github.onPost = { _ in throw ReleaseError("gh exited 1: gh: This workflow run cannot be retried (HTTP 403)") }
        try await scene.approve("rerun")
        await scene.runner.idle()
        #expect(scene.report?.contains("cannot be retried") == true)
        #expect(scene.github.record.actions.last?.outcome == "not_done")
        #expect(scene.waits?.contains("Decide") == true && scene.offer("rerun")?["id"] == "rerun-2")
    }

    /// The answer got lost. The run says whether GitHub took it, and nothing is
    /// asked twice.
    @Test(arguments: [true, false])
    func aLostAnswerIsSettledByReading(_ arrived: Bool) async throws {
        let scene = try await deployFailed()
        scene.github.onPost = { _ in
            if arrived { scene.run(attempt: 2, going, done: false) }
            throw ReleaseError("gh exited 1: connection reset")
        }
        try await scene.approve("rerun")
        await scene.runner.idle()
        #expect(scene.github.posts == [rerunPath])
        #expect(scene.github.record.actions.last?.outcome == (arrived ? "started" : "not_done"))
    }

    @Test(arguments: [true, false])
    func aRestartSettlesItAndAsksNothingAgain(_ arrived: Bool) async throws {
        let scene = try await deployFailed()
        // Crow stopped after the entry was written.
        await scene.runner.stop()
        try await scene.approve("rerun")
        #expect(scene.github.record.actions.last?.outcome == nil)
        if arrived { scene.run(attempt: 2, going, done: false) }
        scene.restart()
        #expect(scene.headline == "Running the failed jobs again")
        await scene.runner.start()
        await scene.runner.idle()
        #expect(scene.github.posts.isEmpty)
        #expect(scene.github.record.actions.last?.outcome == (arrived ? "started" : "not_done"))
    }

    @Test func whatChangedSinceTheCardIsLookedAtBeforeAsking() async throws {
        let outside = try await deployFailed()
        outside.run(attempt: 2, going, done: false)
        try await outside.approve("rerun")
        await outside.runner.idle()
        #expect(outside.github.record.actions.last?.outcome == "outside" && outside.github.posts.isEmpty)

        let off = try await deployFailed()
        let offer = off.offer("rerun")
        off.github.beforeAnswer = nil
        await off.runner.stop()
        try await off.approve(offer)
        off.restart()
        off.on = false
        await off.runner.start()
        await off.runner.idle()
        #expect(off.github.record.actions.last?.outcome == "not_done" && off.github.posts.isEmpty)
    }

    @Test func aRunThatIsStillGoingCantBeRunAgain() async throws {
        let scene = try await Scene { github in
            var run = github.deployRun(failed, done: false)
            run.jobs.append(.init(name: "Clean up", status: "in_progress"))
            return [run]
        }
        #expect(scene.offer("rerun")?.strings("locks") == ["The run hasn't ended yet"])
        #expect(try await scene.approve("rerun")["approved"] == false)
    }
}

@Suite("ReleaseRecovery: cancel the run (crow#2019)")
struct ReleaseRecoveryCancelTests {
    @Test func itShowsOnlyUntilTheDeployJobStarts() async throws {
        let scene = try await running()
        #expect(scene.offers == ["cancel_run"])
        #expect(scene.waits?.contains("cancel") != true)
        scene.run(attempt: 1, going, done: false)
        await scene.look()
        #expect(scene.offers.isEmpty)
    }

    @Test func theCardSaysThatItStoppedInTime() async throws {
        let scene = try await running()
        scene.github.onPost = { _ in }
        try await scene.approve("cancel_run")
        await scene.runner.idle()
        #expect(scene.github.posts == [cancelPath])
        await scene.look()
        #expect(scene.headline == "Cancelling the run")
        #expect(scene.offers.isEmpty)

        scene.run(attempt: 1, (status: "completed", conclusion: "cancelled", ran: false), conclusion: "cancelled")
        await scene.look(minutes: 1)
        #expect(scene.github.record.actions.last?.outcome == "stopped")
        #expect(scene.headline == "Cancelled before the deploy. Production is unchanged")
        #expect(scene.report == "Cancel the run: it stopped before the deploy. GitHub stopped the run before the deploy job started")
        #expect(scene.offers == ["rerun"] && scene.choices == ["next_version"])
    }

    @Test func theCardSaysThatItWasTooLate() async throws {
        // The deploy job started since the card was drawn.
        let started = try await running()
        let offer = started.offer("cancel_run")
        started.run(attempt: 1, going, done: false)
        try await started.approve(offer)
        await started.runner.idle()
        #expect(started.github.posts.isEmpty && started.github.record.actions.last?.outcome == "too_late")
        #expect(started.report?.contains("too late") == true)

        // GitHub says no.
        let refused = try await running()
        refused.github.onPost = { _ in throw ReleaseError("gh exited 1: gh: Cannot cancel a workflow run that is completed. (HTTP 409)") }
        try await refused.approve("cancel_run")
        await refused.runner.idle()
        #expect(refused.github.record.actions.last?.outcome == "too_late")

        // GitHub took it, and the deploy went on all the same.
        let raced = try await running()
        raced.github.onPost = { _ in }
        try await raced.approve("cancel_run")
        await raced.runner.idle()
        raced.run(attempt: 1, (status: "completed", conclusion: "cancelled", ran: true), conclusion: "cancelled")
        await raced.look(minutes: 2)
        #expect(raced.github.record.actions.last?.outcome == "too_late")
        #expect(raced.report?.contains("cancelled partway") == true)
        #expect(raced.headline == "The deploy failed")
    }

    @Test func aRestartWaitsForTheRunToSayHowItEnded() async throws {
        let scene = try await running()
        await scene.runner.stop()
        try await scene.approve("cancel_run")
        scene.restart()
        await scene.runner.start()
        await scene.runner.idle()
        #expect(scene.github.posts.isEmpty && scene.github.record.actions.last?.outcome == "asked")
        scene.run(attempt: 1, passed)
        scene.github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        await scene.look(minutes: 5)
        #expect(scene.headline == "Live" && scene.github.record.actions.last?.outcome == "too_late")
    }

    /// A repo with no deploy job: nothing says when it began to publish, so the
    /// card doesn't either.
    @Test(arguments: [true, false])
    func aPublishThatIsCancelledPartwayMayHavePublished(_ someAreOut: Bool) async throws {
        func publishing(_ status: String, _ conclusion: String?) -> (Fixture) -> [Fixture.Run] {
            { github in
                [Fixture.Run(
                    id: 700, status: status, conclusion: conclusion, started: github.now,
                    jobs: [Fixture.Job(name: "Publish", status: status, conclusion: conclusion)])]
            }
        }
        let scene = try await Scene(publishing("in_progress", nil), recipe: Fixture.publishRecipe)
        let items = scene.offer("cancel_run")?["shown"]?.objectValue?.strings("items")
        #expect(items == ["Cancel run 700 of deploy.yml, attempt 1. What it has published by then stays"])
        scene.github.onPost = { _ in }
        try await scene.approve("cancel_run")
        await scene.runner.idle()
        if someAreOut { scene.github.files = ["api-0.6.0.zip"] }
        scene.github.runs = publishing("completed", "cancelled")(scene.github)
        await scene.look(minutes: 1)

        #expect(scene.github.record.actions.last?.outcome == "partway")
        #expect(scene.report?.contains("Some of it may be published already") == true)
        #expect(scene.report?.contains(someAreOut ? "lacks api-v0.6.0.txt" : "There is no GitHub release v0.6.0") == true)
        #expect(scene.told.last?.contains("may be published already") == true)
        for words in [scene.report ?? "", scene.told.last ?? ""] {
            #expect(!words.contains("before the deploy") && !words.contains("before publishing"))
        }
        #expect(scene.headline == "Publishing was cancelled partway")
        #expect(scene.waits == "Publishing was cancelled partway. Decide how to go on")
    }

    /// The tag was pushed again after the cancel: its run is another one.
    @Test func aCancelEndsWhenAnotherRunTakesItsPlace() async throws {
        let scene = try await running()
        scene.github.onPost = { _ in }
        try await scene.approve("cancel_run")
        await scene.runner.idle()
        await scene.look(minutes: 1)
        #expect(scene.headline == "Cancelling the run")
        var other = scene.github.deployRun(waiting, done: false)
        other.id = 701
        scene.github.runs = [other]
        await scene.look(minutes: 1)
        #expect(scene.headline == "Deploying" && scene.offers == ["cancel_run"])
        #expect(scene.report == "Cancel the run: what came of it isn't known. Another run of the tag started since")
    }

    @Test func aPublishThatWasOutBeforeTheCancelWasTooLate() async throws {
        let scene = try await Scene({ github in
            [Fixture.Run(id: 700, status: "in_progress", started: github.now, jobs: [Fixture.Job(name: "Publish", status: "in_progress")])]
        }, recipe: Fixture.publishRecipe)
        scene.github.onPost = { _ in }
        try await scene.approve("cancel_run")
        await scene.runner.idle()
        scene.github.files = Fixture.published
        scene.github.runs[0].status = "completed"
        scene.github.runs[0].conclusion = "success"
        scene.github.runs[0].jobs = [Fixture.Job(name: "Publish", conclusion: "success")]
        await scene.look(minutes: 1)
        #expect(scene.report == "Cancel the run: it was too late. It was out before the run stopped")
    }
}

@Suite("ReleaseRecovery: roll back (crow#2019)")
struct ReleaseRecoveryRollbackTests {
    private let commands: JSONValue = .array(["gh workflow run rollback.yml -f to=v0.5.9", "./scripts/check-version v0.5.9"])

    @Test func theAgentRunsTheExactCommandsTheOperatorApproved() async throws {
        let scene = try await deployFailed()
        try await scene.choose("rollback")
        #expect(scene.headline == "The deploy failed. The session writes the roll-back")
        #expect(scene.waits == nil && !scene.finished)
        #expect(scene.told.last?.contains("crow release rollback") == true)

        try await scene.rollback(["commands": commands, "note": "Deploys v0.5.9 again"])
        #expect(scene.waits == "Approve the roll-back")
        let offer = try #require(scene.offer("rollback"))
        #expect(offer["shown"]?.objectValue?["items"] == commands)
        #expect(scene.shown["rollback"]?.objectValue?["approval"] == .null)

        try await scene.approve(offer)
        #expect(try await scene.approve(offer)["already"] == true)
        #expect(scene.shown["rollback"]?.objectValue?["approval"] == "rollback-1")
        #expect(scene.told.last?.contains("gh workflow run rollback.yml -f to=v0.5.9\n- ./scripts/check-version v0.5.9") == true)
        #expect(scene.headline == "Being rolled back" && scene.offers.isEmpty)
        // Crow ran nothing itself.
        #expect(scene.github.posts.isEmpty)

        try await scene.rollback(["result": "done", "note": "v0.5.9 answers"])
        #expect(scene.headline == "Rolled back" && scene.production == "Rolled back: v0.5.9 answers")
        #expect(scene.finished && scene.offers.isEmpty && scene.shown["rollback"] == .null)
        #expect(scene.github.record.actions.last?.approval == "rollback-1")
    }

    /// A later tag came, and its deploy ended, while this one was rolled back.
    @Test func aRollbackThatEndsAfterALaterTagIsReplaced() async throws {
        let scene = try await live()
        try scene.change { $0.tests = [ReleaseTest(id: "t1", title: "Buy a plan")] }
        try await scene.rollback(["commands": commands])
        try await scene.approve("rollback")
        scene.github.wait(minutes: 1)
        let later = try scene.github.anotherRelease("v0.6.1", state: .live)
        try scene.github.store.transaction { try ReleaseHandOn.run(later, in: $0, now: scene.github.now) }
        #expect(scene.github.record.replaced == nil)
        try await scene.rollback(["result": "done"])
        #expect(scene.github.record.replaced?.by == later.description)
        #expect(try scene.record("v0.6.1").openTests.map(\.title) == ["Buy a plan"])
    }

    @Test func commandsThatChangeNeedANewApproval() async throws {
        let scene = try await deployFailed()
        try await scene.rollback(["commands": commands])
        let old = scene.offer("rollback")
        try await scene.rollback(["commands": .array(["./scripts/roll-back --hard"])])
        let refused = try await scene.approve(old)
        #expect(refused["approved"] == false)
        #expect(refused.strings("difference").contains("New step: ./scripts/roll-back --hard"))

        try await scene.approve("rollback")
        #expect(scene.shown["rollback"]?.objectValue?["approval"] == "rollback-1")
        try await scene.rollback(["commands": commands])
        #expect(scene.shown["rollback"]?.objectValue?["approval"] == .null)
        #expect(scene.github.record.approvals.last?.ended?.why == "Its commands changed")
        #expect(scene.told.last?.contains("Run nothing until") == true)
        #expect(scene.offer("rollback")?["id"] == "rollback-2")
    }

    @Test func oneThatFailedAsksAgain() async throws {
        let scene = try await deployFailed()
        try await scene.choose("rollback")
        try await scene.rollback(["commands": commands])
        try await scene.approve("rollback")
        scene.github.wait(minutes: 1)
        try await scene.rollback(["result": "failed", "note": "the workflow is disabled"])
        #expect(scene.waits?.contains("Decide how to go on") == true)
        #expect(scene.choices == ["next_version", "rollback"])
        #expect(scene.report == "Roll back: the session ran it, and says it failed. the workflow is disabled")
    }

    /// Someone runs it again on GitHub after the roll-back: that deploys anew.
    @Test(arguments: [true, false])
    func aRunAgainOnGitHubAfterARollbackCounts(_ wasLive: Bool) async throws {
        let scene = wasLive ? try await live() : try await deployFailed()
        try await scene.rollBack()
        #expect(scene.headline == "Rolled back" && scene.laneLocks().isEmpty)
        // Crow goes on looking, although it had ended.
        #expect(!scene.github.watch.ended)
        await scene.look(minutes: 30)
        #expect(scene.headline == "Rolled back" && !scene.github.watch.ended)

        scene.github.version = .success(#"{"build":{"version":"0.5.9"}}"#)
        scene.run(attempt: 2, going, done: false)
        await scene.look(minutes: 5)
        #expect(scene.headline == "Deploying" && !scene.finished)
        #expect(scene.laneLocks() == ["Waits for acme/api@v0.6.0: it is deploying"])
        #expect(scene.approvals["can_close"] == false)
        // It was live before, which says nothing about now.
        #expect(scene.github.record.live == nil)

        scene.run(attempt: 2, passed)
        await scene.look(minutes: 5)
        #expect(scene.github.watch.reason == .notSeenLive)
        scene.github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        await scene.look(minutes: 5)
        #expect(scene.headline == "Live" && scene.production == "Serves v0.6.0" && scene.laneLocks().isEmpty)
        #expect(scene.waitsForIt().isEmpty)
    }

    /// It started again while the approved commands ran.
    @Test func aRunAgainDuringTheRollbackCounts() async throws {
        let scene = try await deployFailed()
        try await scene.rollback(["commands": commands])
        try await scene.approve("rollback")
        scene.run(attempt: 2, going, done: false)
        await scene.look(minutes: 1)
        #expect(scene.headline == "Being rolled back")
        try await scene.rollback(["result": "done"])
        #expect(scene.headline == "Deploying" && scene.laneLocks().count == 1)
    }

    /// Crow sees the deploy going on. A report changes nothing about that, nor
    /// about how the deploy ends.
    @Test(arguments: ["done", "failed"], [true, false])
    func aRollbackReportedDuringADeployDoesntCount(_ result: String, _ deployPasses: Bool) async throws {
        let scene = try await running(going)
        try await scene.rollback(["commands": commands])
        try await scene.rollback(["result": .string(result), "note": "Asked in chat"])
        func isDeploying() async {
            #expect(scene.headline == "Deploying" && !scene.finished)
            #expect(scene.laneLocks() == ["Waits for acme/api@v0.6.0: it is deploying"])
            #expect(scene.approvals["can_close"] == false)
            #expect(await refusal { _ = try await scene.service.close(["release": release, "reason": "x"]) }.contains("during a deploy"))
            #expect(scene.waitsForIt() == ["acme/api@v0.6.0 isn't live yet"])
        }
        await isDeploying()
        #expect(scene.report?.contains("Asked in chat. The deploy was still going, so it doesn't count") == true)
        await scene.look(minutes: 1)
        await isDeploying()

        if deployPasses {
            scene.github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
            scene.run(attempt: 1, passed)
        } else {
            scene.run(attempt: 1, failed, conclusion: "failure")
        }
        await scene.look(minutes: 1)
        #expect(scene.headline == (deployPasses ? "Live" : "The deploy failed"))
        #expect(scene.laneLocks().isEmpty == deployPasses)
        #expect(scene.choices == (deployPasses ? [] : ["next_version", "rollback"]))
    }

    @Test func aFailedRollbackOfALiveReleaseAsksAndHoldsTheLane() async throws {
        let scene = try await live()
        try await scene.rollBack("failed", note: "second command failed")
        func isOpen() {
            #expect(scene.headline == "The roll-back failed" && !scene.finished)
            #expect(scene.production == "Not known. The roll-back failed: second command failed")
            #expect(scene.waits == "The roll-back failed. Decide how to go on")
            #expect(scene.choices == ["next_version", "rollback", "test"] && scene.approvals["can_close"] == true)
            #expect(scene.laneLocks() == ["Waits for acme/api@v0.6.0: rolling it back failed, and you haven't chosen how to go on"])
            #expect(scene.waitsForIt() == ["the roll-back of acme/api@v0.6.0 failed, so whether it is live isn't known"])
        }
        isOpen()
        await scene.look(minutes: 5)
        scene.restart()
        isOpen()
    }

    /// The approved commands may have been running when they were changed, and
    /// nobody said how far they got.
    @Test(arguments: [true, false])
    func approvedCommandsThatChangeOrGoStillHoldTheLane(_ areRemoved: Bool) async throws {
        let scene = try await live()
        try await scene.rollback(["commands": .array(["./one", "./two"])])
        try await scene.approve("rollback")
        #expect(scene.laneLocks() == ["Waits for acme/api@v0.6.0: it is being rolled back"])
        scene.github.wait(minutes: 1)
        try await scene.rollback(areRemoved ? ["remove": true] : ["commands": .array(["./one --fixed", "./two"])])
        func isOpen() {
            #expect(scene.headline == "The roll-back wasn't reported" && !scene.finished)
            #expect(scene.production?.hasPrefix("Not known. The roll-back wasn't reported") == true)
            #expect(scene.waits?.contains("Decide how to go on") == true)
            #expect(scene.laneLocks() == [
                "Waits for acme/api@v0.6.0: how far its roll-back got isn't known, and you haven't chosen how to go on"])
            #expect(scene.waitsForIt() == ["the roll-back of acme/api@v0.6.0 wasn't reported, so whether it is live isn't known"])
            #expect(scene.report?.contains("some may have run") == true)
        }
        isOpen()
        await scene.look(minutes: 5)
        scene.restart()
        isOpen()

        if areRemoved {
            #expect(scene.choices == ["next_version", "rollback", "test"])
            try await scene.choose("test")
            #expect(scene.headline == "Live" && scene.laneLocks().isEmpty)
        } else {
            // The new commands need their own approval, and their result counts.
            #expect(scene.shown["rollback"]?.objectValue?["approval"] == .null && scene.offer("rollback")?["id"] == "rollback-2")
            try await scene.approve("rollback")
            #expect(scene.laneLocks() == ["Waits for acme/api@v0.6.0: it is being rolled back"])
            scene.github.wait(minutes: 1)
            try await scene.rollback(["result": "done"])
            #expect(scene.headline == "Rolled back" && scene.laneLocks().isEmpty)
        }
    }

    /// Commands nobody approved ran nowhere.
    @Test func commandsThatWereNeverApprovedChangeFreely() async throws {
        let scene = try await live()
        try await scene.rollback(["commands": commands])
        try await scene.rollback(["commands": .array(["./other"])])
        try await scene.rollback(["remove": true])
        #expect(scene.headline == "Live" && scene.laneLocks().isEmpty && scene.github.record.actions.isEmpty)
    }

    /// Choosing the next version before the roll-back doesn't answer for it.
    @Test func approvedCommandsThatChangeAskAgainAfterAFailedDeploy() async throws {
        let scene = try await deployFailed()
        try await scene.choose("next_version")
        #expect(scene.laneLocks().isEmpty)
        scene.github.wait(minutes: 1)
        try await scene.rollback(["commands": commands])
        try await scene.approve("rollback")
        try await scene.rollback(["remove": true])
        #expect(scene.laneLocks().count == 1 && scene.waits?.contains("Decide how to go on") == true)
        #expect(scene.production?.hasPrefix("Not known") == true)
    }

    @Test(arguments: ["next_version", "rollback", "test", "close"])
    func afterAFailedRollbackTheOperatorSaysHowToGoOn(_ answer: String) async throws {
        let scene = try await live()
        try await scene.rollBack("failed")
        scene.github.wait(minutes: 1)
        if answer == "close" {
            _ = try await scene.service.close(["release": release, "reason": "Looked at by hand"])
        } else {
            try await scene.choose(answer)
        }
        #expect(scene.waits == nil)
        #expect(scene.laneLocks().isEmpty == (answer != "rollback"))
        switch answer {
        case "next_version": #expect(scene.headline == "The roll-back failed. To be fixed in the next version" && scene.finished)
        case "rollback":
            #expect(scene.headline == "The roll-back failed. The session writes the roll-back" && !scene.finished)
            try await scene.rollBack()
            #expect(scene.headline == "Rolled back" && scene.laneLocks().isEmpty)
        case "test":
            #expect(scene.headline == "Live" && scene.production == "Serves v0.6.0" && scene.choices.isEmpty)
            #expect(scene.told.last?.contains("still live") == true && scene.waitsForIt().isEmpty)
            // Another one that fails asks again.
            scene.github.wait(minutes: 1)
            try await scene.rollBack("failed")
            #expect(scene.laneLocks().count == 1)
        default: #expect(scene.headline == "Closed without testing" && scene.finished)
        }
    }

    @Test func oneThatRanWithoutAnApprovalSaysSo() async throws {
        let scene = try await deployFailed()
        try await scene.rollback(["commands": commands])
        try await scene.rollback(["result": "done"])
        #expect(scene.report?.contains("No approval covered it") == true)
    }

    @Test func nothingIsRolledBackThatNeverReachedProduction() async throws {
        let scene = try await failedBefore()
        try await scene.rollback(["commands": commands])
        #expect(scene.offers == ["rerun"])
    }

    @Test(arguments: ["ls\nrm -r x", "echo \u{202E}abc", "echo a\u{200B}b", "echo\u{00A0}x", "echo \u{1B}[2K"])
    func aCommandThatWouldntShowIsRefused(_ command: String) async throws {
        let scene = try await deployFailed()
        #expect(await refusal { try await scene.rollback(["commands": .array([.string(command)])]) }.contains("wouldn't show"))
        #expect(scene.github.record.rollback == nil)
    }

    @Test func theCallTakesOneThing() async throws {
        let scene = try await deployFailed()
        #expect(await refusal { try await scene.rollback([:]) }.contains("one of them alone"))
        #expect(await refusal { try await scene.rollback(["result": "done"]) }.contains("no roll-back"))
        try await scene.rollback(["commands": commands])
        #expect(await refusal { try await scene.rollback(["result": "perhaps"]) }.contains("done or failed"))
        try await scene.rollback(["remove": true])
        #expect(scene.github.record.rollback == nil)
    }
}

@Suite("ReleaseRecovery: stopping and closing (crow#2019)")
struct ReleaseRecoveryStopTests {
    private func change(_ pr: Int) -> ReleaseChange { ReleaseChange(pr: pr, title: "Change \(pr)", commits: [Fixture.planned]) }

    private func planned() async throws -> Scene {
        let scene = try await Scene()
        try scene.change { $0.changes = [change(11), change(12)] }
        _ = try scene.service.hold(["release": release, "reason": "Not tried on a copy", "change": "12"])
        _ = try scene.service.hold(["release": release, "reason": "Wait for the audit"])
        _ = try scene.service.ask(["release": release, "question": "Ship it on a Friday?"])
        _ = try scene.service.note(["release": release, "kind": "test", "name": "It answers", "result": "open", "effects": .array(["none"])])
        return scene
    }

    /// Whether the next plan is there already, or comes later.
    @Test(arguments: [true, false])
    func aStoppedReleaseHandsItsHoldsToTheNextPlan(_ isPlanned: Bool) async throws {
        let scene = try await planned()
        scene.github.wait(minutes: 1)
        if isPlanned { try scene.plan("v0.6.1", changes: [change(11), change(12), change(13)]) }
        _ = try await scene.service.stop(["release": release, "stopped": true])
        if !isPlanned {
            #expect(scene.github.record.stopped?.movedTo == nil)
            try scene.plan("v0.6.1", changes: [change(11), change(12), change(13)])
        }
        let next = try scene.record("v0.6.1"), old = scene.github.record
        #expect(next.openHolds.map(\.reason) == ["Not tried on a copy", "Wait for the audit"])
        #expect(next.openHolds.map(\.change) == ["#12", nil] && next.openHolds.allSatisfy { $0.from == old.id })
        #expect(next.openQuestions.map(\.question) == ["Ship it on a Friday?"])
        #expect(next.openTests.map(\.title) == ["It answers"] && next.openTests[0].effects == [])
        #expect(old.stopped?.movedTo == next.id && old.openHolds.isEmpty && old.openTests.isEmpty)

        // Again moves nothing twice.
        try scene.github.store.transaction { try ReleaseHandOn.run(ReleaseID("acme/api@v0.6.1"), in: $0, now: scene.github.now) }
        #expect(try scene.record("v0.6.1") == next)

        // Taken back, it holds here as well.
        _ = try await scene.service.stop(["release": release, "stopped": false])
        #expect(scene.github.record.openHolds.count == 2)
        #expect(try scene.record("v0.6.1").openHolds.count == 2)
    }

    @Test func aHoldOfAChangeTheNextPlanDoesntListHoldsAllOfIt() async throws {
        let scene = try await planned()
        scene.github.wait(minutes: 1)
        _ = try await scene.service.stop(["release": release, "stopped": true])
        try scene.plan("v0.6.1", changes: [change(11)])
        #expect(try scene.record("v0.6.1").openHolds.first?.reason == "#12: Not tried on a copy")
        #expect(try scene.record("v0.6.1").openHolds.first?.change == nil)
    }

    @Test func aPlanThatWentQuietIsAskedAboutOnce() async throws {
        let scene = try await Scene()
        scene.github.wait(minutes: 6 * 24 * 60)
        #expect(scene.waits?.contains("7 days") != true && scene.choices.isEmpty)
        scene.github.wait(minutes: 25 * 60)
        #expect(scene.waits == "Nothing has happened for 7 days. Stop it, or keep it" && scene.choices == ["keep"])
        try await scene.choose("keep")
        #expect(scene.waits?.contains("7 days") != true)
        scene.github.wait(minutes: 30 * 24 * 60)
        #expect(scene.waits?.contains("7 days") != true && scene.choices.isEmpty)
    }

    @Test func somethingNotedStartsTheWeekAgain() async throws {
        let scene = try await Scene()
        scene.github.wait(minutes: 6 * 24 * 60)
        _ = try scene.service.note(["release": release, "kind": "check", "name": "CI", "result": "passed"])
        scene.github.wait(minutes: 2 * 24 * 60)
        #expect(scene.choices.isEmpty)
    }

    @Test func aReleaseCantBeClosedDuringADeploy() async throws {
        for scene in [try await running(), try await running(going)] {
            #expect(scene.approvals["can_close"] == false && scene.approvals["close_lock"] == "It can't be closed during a deploy")
            #expect(await refusal { _ = try await scene.service.close(["release": release, "reason": "x"]) }.contains("during a deploy"))
            #expect(scene.github.record.closed == nil)
        }
        let again = try await deployFailed()
        again.github.onPost = { _ in }
        try await again.approve("rerun")
        #expect(await refusal { _ = try await again.service.close(["release": release, "reason": "x"]) }.contains("during a deploy"))
        await again.runner.idle()
    }

    @Test func afterTheDeployItCanBeClosedWithAReason() async throws {
        let scene = try await live()
        for name in ["It answers", "Buy a plan"] {
            _ = try scene.service.note(["release": release, "kind": "test", "name": .string(name), "result": "open", "effects": .array(["writes"])])
        }
        _ = try scene.service.note(["release": release, "kind": "test", "name": "It answers", "result": "passed"])
        _ = try scene.service.note([
            "release": release, "kind": "object", "name": "Test customer 42", "result": "left", "note": "Delete it in the admin page"])
        #expect(!scene.finished && scene.approvals["can_close"] == true)
        #expect(await refusal { _ = try await scene.service.close(["release": release]) }.contains("reason"))

        _ = try await scene.service.close(["release": release, "reason": "The next one is due today"])
        #expect(scene.shown["closed"]?.objectValue?["reason"] == "The next one is due today")
        #expect(scene.headline == "Closed without testing. 1 test object to clean up" && !scene.finished)
        #expect(scene.waits == nil)
        #expect(scene.told.last?.contains("Test customer 42: Delete it in the admin page") == true)

        // The next release takes the test that hadn't run.
        scene.github.wait(minutes: 1)
        try scene.plan("v0.6.1")
        #expect(try scene.record("v0.6.1").openTests.map(\.title) == ["Buy a plan"])
        #expect(scene.github.record.tests.first { $0.title == "Buy a plan" }?.movedTo == "acme/api@v0.6.1")
        #expect(await refusal {
            _ = try scene.service.note(["release": release, "kind": "test", "name": "Buy a plan", "result": "passed"])
        }.contains("moved to acme/api@v0.6.1"))

        _ = try scene.service.note(["release": release, "kind": "object", "name": "Test customer 42", "result": "cleaned"])
        #expect(scene.headline == "Closed without testing" && scene.finished)
        #expect(scene.shown.list("objects").first?["cleaned_at"]?.stringValue != nil)
    }

    /// Its deploy failed after it was closed, which opened it again.
    @Test func aReleaseThatWasOpenedAgainIsClosedAgain() async throws {
        let scene = try await deployFailed()
        try scene.change { $0.closed = ReleaseClosed(at: $0.watch!.since.addingTimeInterval(-60), by: "Sam Doe", reason: "Due today") }
        #expect(await refusal { _ = try await scene.service.close(["release": release, "reason": "x"]) }.contains("choose how to go on"))
        try await scene.choose("rollback")
        #expect(scene.laneLocks() == ["Waits for acme/api@v0.6.0: it failed, and it is to be rolled back"])
        try await scene.rollBack()
        #expect(scene.headline == "Rolled back" && scene.approvals["can_close"] == true)
        _ = try await scene.service.close(["release": release, "reason": "It is back on the old version"])
        #expect(scene.shown["closed"]?.objectValue?["reason"] == "It is back on the old version")
        #expect(scene.approvals["can_close"] == false && scene.finished)
    }

    @Test func onlyAReleaseThatIsOutIsClosed() async throws {
        let planned = try await Scene(), failed = try await deployFailed()
        #expect(await refusal { _ = try await planned.service.close(["release": release, "reason": "x"]) }.contains("stop it instead"))
        #expect(await refusal { _ = try await failed.service.close(["release": release, "reason": "x"]) }.contains("choose how to go on"))
    }

    /// Nothing says how it went, and nobody will look: closing it is the way out.
    @Test func whatCrowCantTellCanBeClosed() async throws {
        let scene = try await Scene { _ in [] }
        _ = try await scene.service.close(["release": release, "reason": "Deployed by hand"])
        #expect(scene.finished && scene.waits == nil)
    }

    /// Someone deleted the tag before its run was seen. Stopping is the way out.
    @Test func aPushedTagThatIsGoneCanBeStopped() async throws {
        let scene = try await Scene()
        try scene.pushed()
        // Not seen yet is normal at first.
        #expect(scene.laneLocks() == ["Waits for acme/api@v0.6.0: it is being tagged"] && scene.approvals["can_stop"] == false)
        scene.github.tag = Fixture.planned
        await scene.look()
        #expect(scene.github.watch.state == .tagged)
        scene.github.tag = nil
        await scene.look(minutes: 20)

        #expect(scene.headline == "The tag isn't on GitHub any more" && !scene.finished)
        #expect(scene.waits?.contains("then stop the release") == true)
        #expect(scene.laneLocks().count == 1 && scene.laneLocks()[0].contains("isn't on GitHub any more"))
        // A version that was tagged is never tagged again.
        #expect(scene.offer("tag") == nil && scene.approvals["can_stop"] == true)

        scene.github.wait(minutes: 1)
        try scene.plan("v0.6.1")
        _ = try await scene.service.stop(["release": release, "stopped": true])
        #expect(scene.headline == "Stopped" && scene.finished && scene.waits == nil && scene.laneLocks().isEmpty)
        #expect(scene.github.record.stopped?.movedTo == "acme/api@v0.6.1")
        _ = try await scene.service.stop(["release": release, "stopped": false])
        #expect(scene.laneLocks().count == 1)
    }

    /// Git took the push, and GitHub's API answers nothing. That says nothing
    /// about the tag, so the lane holds and nobody is told to stop it.
    @Test func aPushedTagIsntGoneWhileGitHubCantBeRead() async throws {
        let scene = try await Scene()
        await scene.look()
        try scene.pushed()
        // It is read once, too early for that to say anything.
        await scene.look(minutes: 1)
        scene.github.tag = Fixture.planned
        scene.github.runs = [scene.github.deployRun(going, done: false)]
        scene.github.offline = true
        for _ in 0..<12 { await scene.look(minutes: 1) }

        #expect(scene.headline == "GitHub can't be read. Crow can't tell how it goes on" && scene.production == "Not known")
        #expect(scene.waits == nil && !scene.finished)
        #expect(scene.approvals["can_stop"] == false && scene.approvals["can_close"] == false)
        #expect(await refusal { _ = try await scene.service.stop(["release": release, "stopped": true]) }.contains("too late to stop"))
        #expect(await refusal { _ = try await scene.service.close(["release": release, "reason": "x"]) }.contains("GitHub can't be read"))
        #expect(scene.laneLocks() == ["Waits for acme/api@v0.6.0: GitHub can't be read, so whether it is deploying isn't known"])
        #expect(scene.offer("tag") == nil)

        // After a day it can be closed. A deploy that shows then counts.
        scene.github.wait(minutes: 24 * 60)
        #expect(scene.waits?.contains("couldn't be read for a day") == true)
        _ = try await scene.service.close(["release": release, "reason": "Seen on GitHub by hand"])
        #expect(scene.headline == "Closed without testing" && scene.finished && scene.waits == nil && scene.laneLocks().isEmpty)
        scene.github.offline = false
        scene.github.runs = [scene.github.deployRun(going, done: false)]
        await scene.look(minutes: 1)
        #expect(scene.headline == "Deploying" && scene.laneLocks() == ["Waits for acme/api@v0.6.0: it is deploying"])
    }

    @Test func aPushedTagShowsOnceGitHubCanBeReadAgain() async throws {
        let scene = try await Scene()
        try scene.pushed()
        scene.github.offline = true
        for _ in 0..<12 { await scene.look(minutes: 1) }
        scene.github.offline = false
        scene.github.tag = Fixture.planned
        await scene.look(minutes: 1)
        #expect(scene.github.watch.state == .tagged && scene.laneLocks() == ["Waits for acme/api@v0.6.0: it is deploying"])
    }

    @Test func oneThatGitHubCouldntBeAskedAboutForADayCanBeClosed() async throws {
        let scene = try await running()
        scene.github.offline = true
        for _ in 0..<3 { await scene.look(minutes: 1) }
        #expect(scene.github.watch.reason == .githubUnreachable && scene.approvals["can_close"] == false)
        scene.github.wait(minutes: 25 * 60)
        #expect(scene.waits?.contains("couldn't be read for a day") == true && scene.approvals["can_close"] == true)
        _ = try await scene.service.close(["release": release, "reason": "The repo is gone"])
        #expect(scene.finished && scene.laneLocks().isEmpty)
    }

    /// GitHub is gone for good, whatever Crow last knew. A day later the card
    /// asks, and closing the release frees its lane.
    @Test(arguments: ["tagged", "running", "overdue", "run again", "run again, answer lost", "pushed", "push, answer lost"])
    func afterADayWithoutGitHubAnyReleaseCanBeClosed(_ before: String) async throws {
        let scene: Scene
        switch before {
        case "tagged":
            scene = try await Scene()
            scene.github.tag = Fixture.planned
            await scene.look()
        case "running": scene = try await running()
        case "overdue":
            scene = try await running()
            await scene.look(minutes: 5 * 60)
            #expect(scene.github.watch.reason == .runOverdue)
        case "pushed", "push, answer lost":
            scene = try await Scene()
            try scene.pushed()
            if before != "pushed" { try scene.change { ($0.actions[0].outcome, $0.actions[0].finishedAt) = (nil, nil) } }
        default:
            scene = try await deployFailed()
            if before == "run again" { scene.github.onPost = { _ in } } else { await scene.runner.stop() }
            try await scene.approve("rerun")
            await scene.runner.idle()
            #expect(scene.github.record.actions.last?.outcome == (before == "run again" ? "started" : nil))
        }
        #expect(scene.laneLocks().count == 1 && scene.approvals["can_close"] == false)

        scene.github.offline = true
        await scene.watcher.load()
        for _ in 0..<(23 * 6) {
            scene.github.wait(minutes: 10)
            await scene.watcher.tick()
        }
        #expect(scene.laneLocks().count == 1 && scene.approvals["can_close"] == false && scene.offers == [])
        for _ in 0..<12 {
            scene.github.wait(minutes: 10)
            await scene.watcher.tick()
        }
        #expect(scene.waits?.contains("couldn't be read for a day") == true && !scene.finished)
        #expect(scene.laneLocks().count == 1 && scene.approvals["can_close"] == true)
        scene.restart()
        _ = try await scene.service.close(["release": release, "reason": "The repo is gone"])
        #expect(scene.finished && scene.waits == nil && scene.laneLocks().isEmpty)
    }

    /// It holds its lane for as long as it goes, so Crow doesn't look away.
    @Test func aRunThatIsOverdueIsFollowedUntilItEnds() async throws {
        let scene = try await running()
        await scene.watcher.load()
        func days(_ count: Double) async throws {
            let end = scene.github.now.addingTimeInterval(count * 24 * 3600)
            while let next = await scene.watcher.nextLook, next < end {
                scene.github.wait(minutes: max(1, next.timeIntervalSince(scene.github.now) / 60))
                await scene.watcher.tick()
            }
        }
        try await days(8)
        #expect(scene.github.watch.reason == .runOverdue && !scene.github.watch.ended)
        scene.run(attempt: 1, failed, conclusion: "failure")
        try await days(0.1)
        #expect(scene.headline == "The deploy failed")
    }

    /// Closing answers what was known then, and not a deploy that comes later.
    @Test func aDeployAfterTheCloseCounts() async throws {
        let scene = try await Scene { _ in [] }
        _ = try await scene.service.close(["release": release, "reason": "Deployed by hand"])
        scene.run(attempt: 1, going, done: false)
        await scene.look(minutes: 5)
        #expect(scene.headline == "Deploying" && !scene.finished && scene.laneLocks().count == 1)
        scene.run(attempt: 1, failed, conclusion: "failure")
        await scene.look(minutes: 5)
        #expect(scene.waits?.contains("Decide how to go on") == true && scene.choices == ["next_version", "rollback"])
        #expect(scene.laneLocks().count == 1)
    }
}
