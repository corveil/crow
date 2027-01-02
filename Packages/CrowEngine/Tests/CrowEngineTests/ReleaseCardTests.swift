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
private let release: JSONValue = .string("acme/api@v0.6.0")
/// The session of the web tests' invented session row.
private let session = "5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21"
private let tests = ["The new version answers", "Read the task count", "Read the service log", "The sign-in page loads"]

/// A deploy job, and no way to tell what is live.
private let noLiveCheck = """
    {"tag_starts": [{"workflow": "deploy.yml", "does": "Deploys"}],
     "deploy": {"kind": "github_job", "workflow": "deploy.yml", "job": "Deploy to production"}, "live": [], "lane": "acme-prod"}
    """

/// A planned release and what was found out about it, through the same calls
/// the CLI makes.
private final class Scene: @unchecked Sendable {
    let github = Fixture()
    let watcher: ReleaseWatcher
    let service: ReleaseRPC

    init(recipe: String? = Fixture.deployRecipe, allow: Bool = true, approving: Bool = false) throws {
        try github.plan(recipe, allow: allow)
        watcher = github.watcher()
        service = github.service(watcher, approving: approving)
        try change { record in
            record.session = session
            record.page = "https://claude.ai/artifact/example"
            let titles = [
                "Add retries to the client", "Move the sessions table", "Show the total on invoices", "Cache the price list",
                "Fix a typo", "Speed up search", "Log slow queries", "Add a dark theme", "Drop an unused flag",
            ]
            record.changes = titles.enumerated().map { index, title in
                ReleaseChange(
                    pr: 11 + index, title: title, url: "https://github.com/acme/api/pull/\(11 + index)",
                    author: "sam", mergedAt: record.createdAt, commits: [Fixture.planned])
            }
        }
    }

    func change(_ change: (inout ReleaseRecord) -> Void) throws {
        try github.store.transaction { store in
            var record = try store.record(github.id)!
            change(&record)
            try store.save(record)
        }
    }

    /// Presses the button of a kind of offer, as the page does.
    func approve(_ kind: String) async throws {
        let approvals = try card()["approvals"]?.objectValue ?? [:]
        let offer = try #require(approvals.list("offers").first { $0["kind"] == .string(kind) })
        let answer = try await service.approve([
            "release": release, "id": try #require(offer["id"]), "shown": try #require(offer["shown"])])
        #expect(answer["approved"] == true)
        // The account's name isn't for a file in a public repo.
        try change { record in
            for index in record.approvals.indices { record.approvals[index].by = "Sam Doe" }
        }
        try github.store.transaction { store in
            guard var recipe = try store.recipe("acme/api") else { return }
            for index in recipe.versions.indices where recipe.versions[index].approved != nil {
                recipe.versions[index].approved?.by = "Sam Doe"
            }
            try store.save(recipe)
        }
    }

    /// The tag is approved, and counts down.
    func approveTag() throws {
        let approvals = try card()["approvals"]?.objectValue ?? [:]
        let offer = try #require(approvals.list("offers").first { $0["kind"] == "tag" })
        let shown = try ReleaseShown(json: offer["shown"])
        try change { record in
            record.approvals.append(ReleaseApproval(
                id: "tag-1", kind: .tag, by: "Sam Doe", at: github.now, commit: record.commit,
                recipeVersion: shown.recipeVersion, items: shown.items, shown: shown))
        }
    }

    func note(
        _ kind: String, _ name: String, _ result: String? = nil, _ words: String? = nil, effects: [String] = [], does: String? = nil
    ) throws {
        var params: [String: JSONValue] = ["release": release, "kind": .string(kind), "name": .string(name)]
        if !effects.isEmpty { params["effects"] = .array(effects.map(JSONValue.string)) }
        params["does"] = does.map(JSONValue.string)
        params["result"] = result.map(JSONValue.string)
        params["note"] = words.map(JSONValue.string)
        _ = try service.note(params)
    }

    /// Nothing stands between the plan and its tag.
    func ready() throws {
        try note("risk", "12", nil, "It rewrites every session row")
        try note("check", "CI on the commit", "passed")
        try note("check", "Nothing deploys to acme-prod", "passed")
        for name in ["CPU", "Error rate", "Response time", "Open connections"] { try note("baseline", name, "taken") }
        github.wait(minutes: 3)
    }

    /// Plans v0.6.1, in the same session.
    func planNext(at date: Date? = nil, after: String? = nil) throws {
        try github.store.transaction { store in
            var next = ReleaseRecord(
                id: try ReleaseID("acme/api@v0.6.1"), commit: Fixture.other, createdAt: date ?? github.now, since: "v0.6.0",
                sinceCommit: Fixture.planned, changes: [], session: session)
            next.after = [after].compactMap { $0 }
            try store.save(next)
        }
    }

    func tagNext() throws {
        try github.store.transaction { store in
            var next = try store.record(try ReleaseID("acme/api@v0.6.1"))!
            next.watch = ReleaseWatch(at: github.now, state: .tagged, detail: "")
            next.watch?.tag = .init(commit: Fixture.other, seenAt: github.now)
            try store.save(next)
        }
    }

    func look() async { await watcher.look(github.id) }

    func tagged() async throws {
        try ready()
        await look()
        github.wait(minutes: 5)
        github.tag = Fixture.planned
        await look()
    }

    /// Tagged, then looked at with `runs`.
    func tagged(_ runs: (Fixture) -> [Fixture.Run]) async throws {
        try await tagged()
        github.wait(minutes: 2)
        github.runs = runs(github)
        github.wait(minutes: 11)
        await look()
    }

    func live(smoke: String? = nil) async throws {
        github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        try await tagged { [$0.deployRun(passed, smoke: smoke, conclusion: smoke == nil ? "success" : "failure")] }
    }

    func shown() throws -> [String: JSONValue] { try service.get(["release": release]).release }
    func card() throws -> [String: JSONValue] { try shown()["card"]?.objectValue ?? [:] }
    func row() throws -> [String: JSONValue] {
        try #require(service.sessionsJSON().arrayValue?.compactMap(\.objectValue).first { $0["id"] == .string(github.id.description) })
    }

    /// "done live", one per step.
    func steps() throws -> [String] {
        try card().list("steps").map { "\($0["state"]?.stringValue ?? "") \($0["text"]?.stringValue ?? "")" }
    }
    func finished() throws -> Bool { try card()["finished"] == .bool(true) }
    func waits() throws -> String? { try card()["waits_on_you"]?.objectValue?["text"]?.stringValue }
}

/// Every state the card can show, by name.
private let scenes: [(name: String, make: @Sendable () async throws -> Scene)] = [
    ("planned", { try Scene() }),
    ("asked", {
        let scene = try Scene()
        try scene.ready()
        _ = try scene.service.hold(["release": release, "reason": .string("The migration isn't tried on a copy"), "change": .string("12")])
        _ = try scene.service.ask(["release": release, "question": .string("May invoices show the total before tax?"), "change": .string("13")])
        try scene.note("check", "Nothing deploys to acme-prod", "failed", "acme/web v2.1 is deploying")
        try scene.note("baseline", "Error rate", "missing", "needs AWS")
        return scene
    }),
    ("ready", {
        let scene = try Scene()
        try scene.ready()
        await scene.look()
        return scene
    }),
    ("tagged_elsewhere", {
        let scene = try Scene()
        try scene.ready()
        scene.github.tag = Fixture.other
        await scene.look()
        return scene
    }),
    ("tagged", {
        let scene = try Scene()
        try await scene.tagged()
        return scene
    }),
    ("deploying", {
        let scene = try Scene()
        try await scene.tagged { [$0.deployRun(going, done: false)] }
        return scene
    }),
    ("failed_before_deploy", {
        let scene = try Scene()
        try await scene.tagged { [$0.deployRun(skipped, build: "failure", conclusion: "failure")] }
        return scene
    }),
    ("deploy_failed", {
        let scene = try Scene()
        try await scene.tagged { [$0.deployRun(failed, conclusion: "failure")] }
        return scene
    }),
    ("cant_tell", {
        let scene = try Scene(allow: false)
        try await scene.tagged { [$0.deployRun(passed)] }
        return scene
    }),
    ("no_live_check", {
        let scene = try Scene(recipe: noLiveCheck)
        try await scene.tagged { [$0.deployRun(passed)] }
        for (index, test) in tests.enumerated() { try scene.note("test", test, index == 0 ? "failed" : "open") }
        return scene
    }),
    ("live_failed_check", {
        let scene = try Scene()
        scene.github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        try await scene.tagged { github in
            var run = github.deployRun(passed, smoke: "failure", conclusion: "failure")
            run.jobs.append(.init(name: "Upload the source maps", conclusion: "failure"))
            return [run]
        }
        return scene
    }),
    ("testing", {
        let scene = try Scene()
        try await scene.live()
        for (index, test) in tests.enumerated() { try scene.note("test", test, index == 0 ? "passed" : "open") }
        return scene
    }),
    ("tested", {
        let scene = try Scene()
        try await scene.live(smoke: "failure")
        for (index, test) in tests.enumerated() { try scene.note("test", test, index == 3 ? "skipped" : "passed") }
        return scene
    }),
    ("published", {
        let scene = try Scene(recipe: Fixture.publishRecipe)
        scene.github.files = Fixture.published
        try await scene.tagged { [$0.deployRun(passed)] }
        return scene
    }),
    ("nothing_to_deploy", {
        let scene = try Scene(recipe: #"{"tag_starts": []}"#)
        try await scene.tagged { _ in [] }
        return scene
    }),
]

/// The same with the trial `release.approvals` on (crow#2018).
private let approvalScenes: [(name: String, make: @Sendable () async throws -> Scene)] = [
    ("approve_start", {
        let scene = try Scene(approving: true)
        try scene.note("test", tests[0], "open", effects: ["none"], does: "Reads /version")
        return scene
    }),
    ("approve_locked", {
        let scene = try Scene(approving: true)
        try scene.ready()
        try await scene.approve("recipe")
        try await scene.approve("reads")
        _ = try scene.service.hold(["release": release, "reason": .string("The migration isn't tried on a copy"), "change": .string("12")])
        try scene.note("check", "Nothing deploys to acme-prod", "failed", "acme/web v2.1 is deploying")
        return scene
    }),
    ("approve_tag", {
        let scene = try Scene(approving: true)
        try scene.ready()
        try await scene.approve("recipe")
        try await scene.approve("reads")
        return scene
    }),
    ("approve_counting", {
        let scene = try Scene(approving: true)
        try scene.ready()
        try await scene.approve("recipe")
        try await scene.approve("reads")
        try scene.approveTag()
        scene.github.wait(minutes: 3.0 / 60)
        return scene
    }),
    ("approve_stopped", {
        let scene = try Scene(approving: true)
        try scene.ready()
        try await scene.approve("recipe")
        try scene.change { $0.stopped = ReleaseStop(at: scene.github.now, by: "Sam Doe") }
        return scene
    }),
    ("approve_tests", {
        let scene = try Scene(approving: true)
        try scene.ready()
        try await scene.approve("recipe")
        try await scene.approve("reads")
        try scene.approveTag()
        try scene.change { record in
            var action = ReleaseAction(id: "a1", kind: "tag", approval: "tag-1", startedAt: scene.github.now)
            action.finishedAt = scene.github.now
            action.outcome = "pushed"
            record.actions = [action]
        }
        try await scene.live()
        try scene.note("test", tests[0], "passed", effects: ["none"], does: "Reads /version")
        try scene.note("test", "Buy a plan", "open", effects: ["writes", "spends"], does: "Buys the cheapest plan with the test card")
        try scene.note("test", "Invite someone", "open", effects: ["writes", "reaches_people"], does: "Mails an invitation to the test inbox")
        try scene.note("finding", "The total is off by a cent", "open", "File it in acme/web")
        return scene
    }),
    ("approve_outside", {
        let scene = try Scene(approving: true)
        try await scene.tagged()
        return scene
    }),
    // Going on after a failure, and closing (crow#2019).
    ("approve_waiting", {
        let scene = try await approved()
        _ = try scene.github.anotherRelease("v0.5.10", state: .running)
        return scene
    }),
    ("approve_quiet", {
        let scene = try await approved()
        scene.github.wait(minutes: 8 * 24 * 60)
        return scene
    }),
    ("approve_deploying", {
        let scene = try await approved()
        try await scene.tagged { [$0.deployRun(waiting, done: false)] }
        return scene
    }),
    ("approve_failed_before_deploy", {
        let scene = try await approved()
        try await scene.tagged { [$0.deployRun(skipped, build: "failure", conclusion: "failure")] }
        return scene
    }),
    ("approve_deploy_failed", {
        let scene = try await approved()
        try await scene.tagged { [$0.deployRun(failed, conclusion: "failure")] }
        return scene
    }),
    ("approve_rollback", {
        let scene = try await approved()
        try await scene.tagged { [$0.deployRun(failed, conclusion: "failure")] }
        _ = try await scene.service.rollback([
            "release": release, "note": "Deploys v0.5.9 again",
            "commands": .array(["gh workflow run rollback.yml -f to=v0.5.9", "./scripts/check-version  v0.5.9"])])
        return scene
    }),
    ("approve_failed_check", {
        let scene = try await approved()
        scene.github.version = .success(#"{"build":{"version":"0.6.0"}}"#)
        try await scene.tagged { github in
            var run = github.deployRun(passed, conclusion: "failure")
            run.jobs.append(.init(name: "Upload the source maps", conclusion: "failure"))
            return [run]
        }
        return scene
    }),
    ("approve_cant_tell", {
        let scene = try await approved()
        try await scene.tagged { [$0.deployRun(passed)] }
        scene.github.wait(minutes: 20)
        return scene
    }),
    ("approve_in_test", {
        let scene = try await approved()
        try await scene.live()
        try scene.note("test", tests[0], "open", effects: ["none"])
        try scene.note("object", "Test customer 42", "left", "Delete it in the admin page")
        return scene
    }),
    ("approve_closed", {
        let scene = try await approved()
        try await scene.live()
        try scene.note("test", tests[0], "open", effects: ["none"])
        try scene.note("object", "Test customer 42", "left", "Delete it in the admin page")
        try scene.change { record in
            record.closed = ReleaseClosed(at: scene.github.now, by: "Sam Doe", reason: "The next one is due today")
            record.tests[0].movedTo = "acme/api@v0.6.1"
        }
        return scene
    }),
    // The checks that wait for a date (crow#2021).
    ("approve_later", {
        let scene = try await approved()
        try await scene.live()
        try scene.note("test", tests[2], "open", effects: ["none"])
        try await scene.approve("reads")
        func later(_ name: String, _ what: String, _ days: Int, by: String = "session") throws {
            _ = try scene.service.note([
                "release": release, "kind": "later", "name": .string(name), "result": "open", "test": .string(tests[2]),
                "when": .string("deploy+\(days)d"), "note": .string(what), "by": .string(by)])
        }
        try later("logs#1", "No new kind of error in the log", 1)
        try later("logs#2", "CPU is where it was", 1)
        try later("logs#3", "Memory doesn't grow", 1)
        try later("mail#1", "The weekly mail has its new footer", 1, by: "person")
        try later("bill#1", "The month's invoices add up", 7)
        scene.github.wait(minutes: 26 * 60)
        try scene.change { record in
            for index in 0..<3 {
                var run = ReleaseLaterRun(session: "7A0C6B0E-52E1-4D1B-8D3A-1F0B7F6B1C22", startedAt: scene.github.now)
                run.openedAt = scene.github.now
                record.later?[index].runs = [run]
            }
        }
        for (name, result, note) in [("logs#1", "failed", "412 timeouts since the deploy, 3 the day before"), ("logs#2", "passed", "41%, was 40%")] {
            _ = try scene.service.note(["release": release, "kind": "later", "name": .string(name), "result": .string(result), "note": .string(note)])
        }
        return scene
    }),
    ("approve_tested", {
        let scene = try await approved()
        try await scene.live()
        try scene.note("test", tests[0], "passed", effects: ["none"])
        try scene.change { record in
            record.closed = ReleaseClosed(at: scene.github.now, by: "Crow", reason: "Every check has a result, and none failed")
            record.closed?.tested = true
        }
        return scene
    }),
]

/// Ready to tag, with its recipe and its checks approved.
private func approved() async throws -> Scene {
    let scene = try Scene(approving: true)
    try scene.ready()
    try await scene.approve("recipe")
    try await scene.approve("reads")
    return scene
}

private func scene(_ name: String) async throws -> Scene {
    try await (scenes + approvalScenes).first { $0.name == name }!.make()
}

@Suite("ReleaseCard (crow#2017)")
struct ReleaseCardTests {
    @Test(arguments: [
        ("planned", ["now no checks yet", "later not yet", "later not yet", "later not yet"]),
        ("asked", ["waits 1 open question", "later not yet", "later not yet", "later not yet"]),
        ("ready", ["done 9 changes", "waits your go", "later not yet", "later not yet"]),
        ("tagged_elsewhere", ["done 9 changes", "problem at another commit", "later not yet", "later not yet"]),
        ("tagged", ["done 9 changes", "done pushed", "now waiting for it to start", "later not yet"]),
        ("deploying", ["done 9 changes", "done pushed", "now running", "later not yet"]),
        ("failed_before_deploy", ["done 9 changes", "done pushed", "problem never started", "later not yet"]),
        ("deploy_failed", ["done 9 changes", "done pushed", "problem failed", "later not yet"]),
        ("cant_tell", ["done 9 changes", "done pushed", "unknown can't tell yet", "later not yet"]),
        ("no_live_check", ["done 9 changes", "done pushed", "unknown the job passed", "problem 1 of 4 failed, 3 of 4 to go"]),
        ("live_failed_check", ["done 9 changes", "done pushed", "flawed live, a check failed", "later none listed"]),
        ("testing", ["done 9 changes", "done pushed", "done live", "now 3 of 4 to go"]),
        ("tested", ["done 9 changes", "done pushed", "done live", "done 3 passed, 1 skipped"]),
        ("published", ["done 9 changes", "done pushed", "done published", "later none listed"]),
        ("nothing_to_deploy", ["done 9 changes", "done pushed", "done nothing to deploy", "later none listed"]),
        ("approve_start", ["now no checks yet", "later not yet", "later not yet", "later not yet"]),
        ("approve_locked", ["held on hold", "later not yet", "later not yet", "later not yet"]),
        ("approve_tag", ["done 9 changes", "waits your go", "later not yet", "later not yet"]),
        ("approve_counting", ["done 9 changes", "now in a few seconds", "later not yet", "later not yet"]),
        ("approve_stopped", ["held stopped", "later not yet", "later not yet", "later not yet"]),
        ("approve_tests", ["done 9 changes", "done pushed", "done live", "now 2 of 3 to go"]),
        ("approve_outside", ["done 9 changes", "done pushed", "now waiting for it to start", "later not yet"]),
        ("approve_waiting", ["held behind acme/api@v0.5.10", "later not yet", "later not yet", "later not yet"]),
        ("approve_quiet", ["done 9 changes", "waits your go", "later not yet", "later not yet"]),
        ("approve_deploying", ["done 9 changes", "done pushed", "now running", "later not yet"]),
        ("approve_failed_before_deploy", ["done 9 changes", "done pushed", "problem never started", "later not yet"]),
        ("approve_deploy_failed", ["done 9 changes", "done pushed", "problem failed", "later not yet"]),
        ("approve_rollback", ["done 9 changes", "done pushed", "problem failed", "later not yet"]),
        ("approve_failed_check", ["done 9 changes", "done pushed", "flawed live, a check failed", "later none listed"]),
        ("approve_cant_tell", ["done 9 changes", "done pushed", "unknown can't tell yet", "later not yet"]),
        ("approve_in_test", ["done 9 changes", "done pushed", "done live", "now 1 of 1 to go"]),
        ("approve_closed", ["done 9 changes", "done pushed", "done live", "held 1 test moved to v0.6.1"]),
        ("approve_later", ["done 9 changes", "done pushed", "done live", "problem 1 later check failed, 1 of 1 to go"]),
        ("approve_tested", ["done 9 changes", "done pushed", "done live", "done 1 passed"]),
    ])
    func theFourSteps(_ name: String, _ steps: [String]) async throws {
        let scene = try await scene(name)
        #expect(try scene.steps() == steps)
        let labels = try scene.card().list("steps").compactMap { $0["label"]?.stringValue }
        #expect(labels == ["Plan", "Tag", name == "published" ? "Publish" : "Deploy", "Test"])
        // A step that is done says when.
        for step in try scene.card().list("steps") where step["state"] == .string("done") {
            #expect(step["at"]?.stringValue != nil, "\(name): \(step)")
        }
    }

    /// The Inbox's line is the card's own, so the two can't disagree.
    @Test(arguments: scenes.map(\.name))
    func theInboxSaysWhatTheCardSays(_ name: String) async throws {
        let scene = try await scene(name)
        let card = try scene.card(), row = try scene.row()
        #expect(row["headline"] == card["headline"])
        #expect(row["waits_on_you"] == card["waits_on_you"])
        #expect(row["finished"] == card["finished"])
        #expect(row["session_id"] == .string(session))
        let waiting: Set = [
            "asked", "ready", "tagged_elsewhere", "failed_before_deploy", "deploy_failed", "cant_tell", "live_failed_check",
        ]
        #expect((try scene.waits() != nil) == waiting.contains(name))
        let finished: Set = ["tested", "published", "nothing_to_deploy"]
        #expect(card["finished"] == .bool(finished.contains(name)))
    }

    @Test func productionInPlainWords() async throws {
        func production(_ name: String) async throws -> String? { try await scene(name).card()["production"]?.stringValue }
        #expect(try await production("ready") == nil)
        #expect(try await production("deploying") == "The deploy job is changing it now")
        #expect(try await production("failed_before_deploy") == "Unchanged")
        #expect(try await production("deploy_failed")?.contains("0.5.9") == true)
        #expect(try await production("testing") == "Serves v0.6.0")
        #expect(try await production("published") == nil)
    }

    @Test func aCheckOfAnotherCommitDoesntMakeItReady() async throws {
        let scene = try await scene("ready")
        try scene.change { $0.commit = Fixture.other }
        #expect(try scene.steps()[0] == "now 2 checks to repeat")
        #expect(try scene.waits() == nil)
    }

    /// One check that passes on the new commit doesn't speak for the one that
    /// failed on the old one.
    @Test func aCheckThatFailedAtTheOldCommitHasToRunAgain() async throws {
        let scene = try Scene()
        try scene.note("check", "CI", "failed")
        try scene.change { $0.commit = Fixture.other }
        try scene.note("check", "Nothing deploys to acme-prod", "passed")
        #expect(try scene.steps()[0] == "now 1 check to repeat")
        #expect(try scene.waits() == nil)
        try scene.note("check", "CI", "passed")
        #expect(try scene.card()["headline"] == .string("Ready to tag"))
    }

    /// It waits on the operator since the release before it went live, not since
    /// its last note.
    @Test func aPlanFreedByAnotherReleaseWaitsSinceThen() async throws {
        let scene = try await scene("ready")
        let other = try scene.github.anotherRelease("v0.5.10", state: .running)
        // Planned first: a later version that was tagged would end this plan.
        let earlier = scene.github.record.createdAt.addingTimeInterval(-60)
        try scene.github.store.transaction { store in
            var record = try store.record(other)!
            record.createdAt = earlier
            try store.save(record)
        }
        try scene.change { $0.after = [other.description] }
        #expect(try scene.steps()[0] == "held behind \(other)")
        #expect(try scene.waits() == nil)
        scene.github.wait(minutes: 90)
        try scene.github.store.transaction { store in
            var record = try store.record(other)!
            record.live = ReleaseLive(at: scene.github.now, evidence: "", recipeVersion: 1)
            try store.save(record)
        }
        let freed = SharedISO8601.plain.string(from: scene.github.now)
        #expect(try scene.card()["waits_on_you"]?.objectValue?["since"] == .string(freed))
        #expect(try scene.card().list("steps")[0]["at"] == .string(freed))
    }

    // MARK: A recipe that can't tell what is live

    @Test(arguments: [
        ([], "later none listed", "Deployed. Crow can't tell what is live", false),
        (["open", "open"], "now 2 of 2 to go", "Deployed. Crow can't tell what is live", false),
        (["passed", "passed"], "done 2 passed", "Deployed. Crow can't tell what is live. The tests are done", true),
        (["passed", "failed"], "problem 1 of 2 failed", "Deployed. Crow can't tell what is live. 1 test failed", true),
        (["open", "failed"], "problem 1 of 2 failed, 1 of 2 to go", "Deployed. Crow can't tell what is live. 1 test failed", false),
    ] as [([String], String, String, Bool)])
    func theTestsShowWithoutALiveCheck(_ results: [String], _ step: String, _ headline: String, _ finished: Bool) async throws {
        let scene = try Scene(recipe: noLiveCheck)
        try await scene.tagged { [$0.deployRun(passed)] }
        #expect(scene.github.watch.reason == .noLiveCheck)
        for (index, result) in results.enumerated() { try scene.note("test", "Test \(index)", result) }
        #expect(try scene.steps()[3] == step)
        #expect(try scene.card()["headline"] == .string(headline))
        #expect(try scene.card()["finished"] == .bool(finished))
        #expect(try scene.waits() == nil)
    }

    /// In every state after the tag, a failed test is in the step.
    @Test(arguments: ["tagged", "deploying", "deploy_failed", "cant_tell", "live_failed_check", "published"])
    func aFailedTestIsNeverNotYet(_ name: String) async throws {
        let scene = try await scene(name)
        try scene.note("test", "It answers", "failed")
        #expect(try scene.steps()[3] == "problem 1 of 1 failed")
    }

    @Test(arguments: ["deploy_failed", "failed_before_deploy", "tagged_elsewhere"])
    func aFailureStopsWaitingOnceTheNextVersionIsPlanned(_ name: String) async throws {
        let scene = try await scene(name)
        #expect(try scene.waits() != nil)
        scene.github.wait(minutes: 5)
        try scene.planNext()
        #expect(try scene.waits() == nil)
        #expect(try scene.card()["finished"] == .bool(true))
    }

    /// v0.6.1 was planned while v0.6.0 was still a plan: that isn't an answer to
    /// what then happens to v0.6.0.
    @Test func aVersionPlannedBeforeAFailureDoesntAnswerIt() async throws {
        let scene = try Scene()
        scene.github.wait(minutes: 1)
        try scene.planNext(after: scene.github.id.description)
        try await scene.tagged { [$0.deployRun(going, done: false)] }
        #expect(try scene.waits() == nil)
        #expect(try scene.card()["finished"] == .bool(false))

        scene.github.runs = [scene.github.deployRun(failed, conclusion: "failure")]
        scene.github.wait(minutes: 5)
        await scene.look()
        #expect(try scene.waits() == "The deploy failed. Decide how to go on")
        #expect(try scene.card()["finished"] == .bool(false))
        // One entry: the next version waits for this one, not for the operator.
        let rows = scene.service.sessionsJSON().arrayValue?.compactMap(\.objectValue) ?? []
        #expect(rows.count == 2)
        #expect(rows.filter { $0["waits_on_you"] != .null }.map { $0["id"] } == [release])

        // Tagging it all the same is one.
        scene.github.wait(minutes: 5)
        try scene.tagNext()
        #expect(try scene.waits() == nil)
        #expect(try scene.card()["finished"] == .bool(true))
    }

    @Test(arguments: ["tagged_elsewhere", "failed_before_deploy", "cant_tell", "live_failed_check"])
    func norDoesItHideAnyOtherTrouble(_ name: String) async throws {
        let scene = try await scene(name)
        let before = try scene.waits()
        try scene.planNext(at: scene.github.record.createdAt.addingTimeInterval(1))
        #expect(try scene.waits() == before && before != nil)
        #expect(try scene.card()["finished"] == .bool(false))
    }

    /// Its tests go on until the next version is tagged, not only planned.
    @Test func aReleaseInTestIsntFinishedByAPlan() async throws {
        let scene = try await scene("testing")
        scene.github.wait(minutes: 5)
        try scene.planNext()
        #expect(try scene.card()["finished"] == .bool(false))
        try scene.tagNext()
        #expect(try scene.card()["finished"] == .bool(true))
    }

    @Test func aVersionReplacedByALaterOneSaysSo() async throws {
        let scene = try await scene("testing")
        scene.github.wait(minutes: 60)
        _ = try scene.github.anotherRelease("v0.7.0", state: .live)
        #expect(try scene.card()["production"] == .string("v0.7.0 has replaced v0.6.0"))
    }

    /// Production shows the old version for a while after a deploy.
    @Test func anOldVersionJustAfterTheDeployWaitsOnNobody() async throws {
        let scene = try Scene()
        try await scene.tagged { [$0.deployRun(passed)] }
        #expect(scene.github.watch.reason == .notSeenLive)
        #expect(try scene.waits() == nil)
        scene.github.wait(minutes: 20)
        #expect(try scene.waits()?.contains("doesn't show v0.6.0") == true)
    }

    // MARK: How old it is

    @Test func theCardSaysWhenGitHubWasReadAndWhenItCantBe() async throws {
        let scene = try await scene("deploying")
        func look() throws -> [String: JSONValue] { try scene.card()["look"]?.objectValue ?? [:] }
        let read = SharedISO8601.plain.string(from: scene.github.now)
        #expect(try look()["at"] == .string(read))
        #expect(try look()["late"] == .bool(false) && look()["failing"] == .bool(false))

        scene.github.offline = true
        for _ in 0..<3 {
            scene.github.wait(minutes: 1)
            await scene.look()
        }
        #expect(try look()["failing"] == .bool(true))
        #expect(try look()["problem"]?.stringValue?.contains("GitHub couldn't be read") == true)
        #expect(try look()["at"] == .string(read))

        scene.github.offline = false
        await scene.look()
        #expect(try look()["failing"] == .bool(false) && look()["problem"] == .null)

        // Nothing looks any more.
        scene.github.wait(minutes: 240)
        #expect(try look()["late"] == .bool(true))
    }

    @Test func aRestartedCrowSaysItHasntReadYet() async throws {
        let scene = try await scene("deploying")
        let restarted = scene.github.service(scene.github.watcher())
        let card = try restarted.get(["release": release]).release["card"]?.objectValue
        #expect(card?["look"]?.objectValue?["at"] == .null)
    }

    // MARK: The Inbox's rows

    @Test func waitsOnYouHasOneShape() async throws {
        let scene = try await scene("deploy_failed")
        let listed = try scene.service.list([:]).list("releases")[0]["waits_on_you"]
        #expect(listed?.objectValue?["text"]?.stringValue?.isEmpty == false)
        #expect(try listed == scene.card()["waits_on_you"] && listed == scene.row()["waits_on_you"])
    }

    @Test func aReleaseWithoutASessionHasNoRowAndABrokenRecordHasOne() throws {
        let scene = try Scene()
        try scene.change { $0.session = nil }
        #expect(scene.service.sessionsJSON() == .array([]))

        let files = try FileManager.default.subpathsOfDirectory(atPath: scene.github.folder.path)
        let file = try #require(files.first { $0.contains("v0.6.0") && $0.hasSuffix(".json") })
        try Data("{".utf8).write(to: scene.github.folder.appendingPathComponent(file))
        scene.github.wait(minutes: 1)
        let row = try scene.row()
        #expect(row["id"] == release)
        #expect(row["unreadable"]?.stringValue?.isEmpty == false)
    }

    @Test func theRowsFollowAWriteAtOnce() throws {
        let scene = try Scene()
        #expect(try scene.row()["waits_on_you"] == .null)
        _ = try scene.service.ask(["release": release, "question": .string("Ship the typo fix?")])
        #expect(try scene.row()["waits_on_you"]?.objectValue?["text"] == .string("Answer: Ship the typo fix?"))
    }

    // MARK: Notes

    @Test func aNoteIsReplacedAndRemovedByItsName() throws {
        let scene = try Scene()
        try scene.note("check", "CI", "failed", "a flaky test")
        try scene.note("check", "CI", "passed")
        let notes = try scene.shown().list("notes")
        #expect(notes.count == 1)
        #expect(notes[0]["result"] == .string("passed"))
        #expect(notes[0]["commit"] == .string(Fixture.planned))
        _ = try scene.service.note(["release": release, "kind": .string("check"), "name": .string("CI"), "remove": .bool(true)])
        #expect(try scene.shown()["notes"] == .array([]))
    }

    @Test func aTestIsListedThenGetsItsResult() throws {
        let scene = try Scene()
        try scene.note("test", "It answers", "open")
        try scene.note("test", "It is fast", "open")
        try scene.note("test", "It answers", "failed", "a 500")
        let listed = scene.github.record.tests
        #expect(listed.map(\.id) == ["t1", "t2"])
        #expect(listed[0].result == "failed" && listed[0].at == scene.github.now && listed[0].note == "a 500")
        #expect(listed[1].result == nil && listed[1].at == nil)
    }

    @Test(arguments: [
        ("risk", "12", nil, nil, "why it is risky"),
        ("risk", "99", nil, "big", "99"),
        ("risk", "12", "passed", "big", "no result"),
        ("check", "CI", "taken", nil, "passed or failed"),
        ("check", "CI", nil, nil, "passed or failed"),
        ("baseline", "CPU", "passed", nil, "taken or missing"),
        ("test", "It answers", "done", nil, "open or passed"),
        ("approval", "Tag", "passed", nil, "isn't a kind of note"),
    ] as [(String, String, String?, String?, String)])
    func aNoteThatMakesNoSenseIsRefused(_ kind: String, _ name: String, _ result: String?, _ note: String?, _ why: String) async throws {
        let scene = try Scene()
        let words = await refusal { try scene.note(kind, name, result, note) }
        #expect(words.contains(why), "\(words)")
        #expect(scene.github.record.notes == nil && scene.github.record.tests.isEmpty)
    }

    // MARK: Approvals (crow#2018)

    @Test(arguments: [
        ("approve_start", "Approve the recipe and 2 checks"), ("approve_locked", nil), ("approve_tag", "Ready to tag. Tag it, or say what holds it"),
        ("approve_counting", nil), ("approve_stopped", nil), ("approve_tests", "Approve 2 tests and filing 1 finding"),
    ] as [(String, String?)])
    func aReleaseWaitsOnYouForWhatCanBeApproved(_ name: String, _ words: String?) async throws {
        let scene = try await scene(name)
        #expect(try scene.waits() == words)
        #expect(try scene.row()["waits_on_you"] == scene.card()["waits_on_you"])
    }

    /// Tagged by hand, with nothing approved: as every release from before the
    /// trial was turned on.
    @Test func aFinishedReleaseAsksForNothingItNoLongerNeeds() async throws {
        let scene = try Scene(approving: true)
        #expect(try scene.waits() == "Approve the recipe and 1 check")
        try await scene.live()
        try scene.note("test", tests[0], "passed", effects: ["none"])
        #expect(try scene.card()["headline"] == "Live and tested")
        #expect(try scene.waits() == nil && scene.finished())
        let offers = try scene.card()["approvals"]?.objectValue?.list("offers") ?? []
        #expect(offers.map { $0["kind"] } == ["recipe", "reads"], "they can still be approved")

        // What the session asks for now is needed.
        scene.github.wait(minutes: 1)
        _ = try scene.service.addRead(["release": release, "check": "Read the slow query log"])
        #expect(try scene.waits() == "Approve 2 checks" && !scene.finished())
        try await scene.approve("reads")
        #expect(try scene.waits() == nil && scene.finished())
        try scene.note("test", "Buy a plan", "open", effects: ["spends"])
        #expect(try scene.waits() == "Approve 1 test")
    }

    /// With the trial on, planning the next version isn't an answer to a
    /// failure: it stays locked until the operator says so (crow#2019).
    @Test func aFailedReleaseAsksUntilSomeoneChoseOrTaggedALaterOne() async throws {
        let scene = try Scene(approving: true)
        try await scene.tagged { [$0.deployRun(failed)] }
        #expect(try scene.waits()?.contains("Decide how to go on") == true)
        scene.github.wait(minutes: 1)
        try scene.planNext()
        #expect(try scene.waits()?.contains("Decide how to go on") == true)
        try scene.tagNext()
        #expect(try scene.waits() == nil && scene.finished())
    }

    @Test func theRecipesWordsNameAllOfIt() throws {
        func words(_ live: String, _ rest: String = "") throws -> [String] {
            let json = "{\"tag_starts\": []\(rest), \"live\": [\(live)]}"
            return try ReleaseRecipe(json: try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))).words
        }
        let url = #""kind": "version_url", "url": "https://api.example.com/version""#
        #expect(try words("{\(url), \"field\": \"build.sha\", \"reports\": \"commit\"}", #", "lane": "acme-prod""#) == [
            "The tag starts nothing", "It shares the production system acme-prod with every repo that names it",
            "To tell what is live: Read https://api.example.com/version, where the field 'build.sha' is the commit",
        ])
        #expect(try words("{\(url)}").last == "To tell what is live: Read https://api.example.com/version, which has the version in its text")
    }

    @Test func withTheTrialOffTheCardHasNothingToApprove() async throws {
        for (name, make) in scenes { #expect(try await make().card()["approvals"] == nil, "\(name)") }
    }

    /// The page reads the open release about once a second, and crowd answers
    /// "unchanged" when the reply is the same (`RPCReplyDigest`). A value that
    /// moves with the clock on every call would end that without a word. Only the
    /// countdown before a push does, and the page needs each second of it.
    @Test func aReadASecondLaterIsTheSame() async throws {
        for (name, make) in scenes + approvalScenes {
            let scene = try await make()
            let first = try scene.shown()
            for second in 1...5 {
                scene.github.wait(minutes: 1.0 / 60)
                let same = try scene.shown() == first
                #expect(same == (name != "approve_counting"), "\(name), \(second) s later")
            }
        }
    }

    // MARK: The web tests' fixtures

    /// What `release-get` and `list-sessions` say in each state, which
    /// `release-card.test.js` and `layout.test.js` draw. A change here changes
    /// the file: `CROW_UPDATE_FIXTURES=1 bash scripts/swift-pkg.sh test
    /// CrowEngine --filter ReleaseCard`.
    @Test func theWebTestsDrawWhatCrowdSends() async throws {
        var made: [String: JSONValue] = [:]
        for (name, make) in scenes + approvalScenes {
            let scene = try await make()
            made[name] = .object([
                "now": .string(SharedISO8601.plain.string(from: scene.github.now)),
                "row": .object(try scene.row()), "release": .object(try scene.shown()),
            ])
        }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../CrowDaemon/web-tests/fixtures/release-cards.json").standardizedFileURL
        if ProcessInfo.processInfo.environment["CROW_UPDATE_FIXTURES"] == "1" {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            // One state a line, so a diff names the states that changed.
            let lines = try made.sorted { $0.key < $1.key }.map {
                "\"\($0.key)\": " + String(decoding: try encoder.encode($0.value), as: UTF8.self)
            }
            try Data(("{\n" + lines.joined(separator: ",\n") + "\n}\n").utf8).write(to: file)
        }
        let kept = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: file))
        #expect(Set(kept.keys) == Set(made.keys))
        for (name, value) in made { #expect(kept[name] == value, "\(name) changed: see this test's comment") }
    }
}
