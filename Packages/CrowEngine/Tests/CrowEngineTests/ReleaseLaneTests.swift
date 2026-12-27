import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// `acme/api` v0.6.0 can be tagged, with real git, and shares its lane with
/// `acme/web` (crow#2019).
private final class LaneScene: @unchecked Sendable {
    let api: ApprovalFixture
    static let web: JSONValue = "acme/web@v2.0.0"

    init() async throws {
        api = try await ApprovalFixture()
        try await api.ready()
        try await api.approve("reads")
    }

    var now: Date { api.repo.now }

    static func recipe(lane: String) throws -> ReleaseRecipe {
        let json = """
            {"tag_starts": [{"workflow": "deploy.yml", "does": "Deploys"}],
             "deploy": {"kind": "github_job", "workflow": "deploy.yml", "job": "Deploy"}, "live": [], "lane": "\(lane)"}
            """
        return try ReleaseRecipe(json: try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))
    }

    func setRecipe(_ repo: String, lane: String) throws {
        try api.store.transaction { store in
            var history = try store.recipe(repo) ?? ReleaseRecipeHistory(repo: repo)
            _ = history.save(try Self.recipe(lane: lane), at: now, session: nil)
            history.versions[history.versions.count - 1].approved = .init(by: "Sam Doe", at: now)
            try store.save(history)
        }
    }

    /// Another release, tagged in `state`, or ready to be tagged.
    @discardableResult
    func add(
        _ id: String, _ state: ReleaseWatch.State? = nil, _ reason: ReleaseWatch.Reason? = nil, created: TimeInterval = -3600,
        _ change: (inout ReleaseRecord) -> Void = { _ in }
    ) throws -> ReleaseID {
        let id = try ReleaseID(id), commit = String(repeating: "c", count: 40)
        try api.store.transaction { store in
            var record = ReleaseRecord(
                id: id, commit: commit, createdAt: now.addingTimeInterval(created), since: "v0", sinceCommit: commit, changes: [],
                recipeVersion: try store.recipe(id.repo)?.current?.version)
            record.notes = [ReleaseNote(kind: .check, name: "CI", result: "passed", note: nil, at: now, session: nil, commit: commit)]
            if let state {
                record.watch = ReleaseWatch(at: now.addingTimeInterval(created), state: state, reason: reason, detail: "")
                record.watch?.tag = .init(commit: commit, seenAt: now.addingTimeInterval(created))
                if state == .live { record.live = ReleaseLive(at: now, evidence: "") }
            }
            change(&record)
            try store.save(record)
        }
        return id
    }

    func change(_ id: String, _ change: (inout ReleaseRecord) -> Void) throws {
        try api.store.transaction { store in
            var record = try store.record(ReleaseID(id))!
            change(&record)
            try store.save(record)
        }
    }

    func record(_ id: String) throws -> ReleaseRecord { try api.store.transaction { try $0.record(ReleaseID(id))! } }

    func approveTag(of release: JSONValue) async throws -> [String: JSONValue] {
        let card = try api.service.get(["release": release]).release["card"]?.objectValue
        let offer = try #require(card?["approvals"]?.objectValue?.list("offers").first { $0["kind"] == "tag" })
        return try await api.service.approve(["release": release, "id": try #require(offer["id"]), "shown": try #require(offer["shown"])])
    }
}

@Suite("ReleaseLane: one release at a time (crow#2019)", .serialized)
struct ReleaseLaneTests {
    @Test(arguments: [
        (.tagged, nil, "it is deploying"), (.running, nil, "it is deploying"),
        (.cantTell, .runOverdue, "Crow can't tell whether it is still deploying"),
        (.cantTell, .githubUnreachable, "Crow can't tell whether it is still deploying"),
        (.cantTell, .notSeenLive, "Crow can't tell yet how it went"),
        (.failedBeforeDeploy, nil, "it failed, and you haven't chosen how to go on"),
        (.deployFailed, nil, "it failed, and you haven't chosen how to go on"),
        (.publishFailed, nil, "it failed, and you haven't chosen how to go on"),
        (.live, nil, nil), (.liveWithFailedCheck, nil, nil), (.nothingToDeploy, nil, nil), (.cantTell, .noLiveCheck, nil),
    ] as [(ReleaseWatch.State, ReleaseWatch.Reason?, String?)])
    func theTagWaitsForAnEarlierReleaseOfTheRepo(_ state: ReleaseWatch.State, _ reason: ReleaseWatch.Reason?, _ why: String?) async throws {
        let scene = try await LaneScene()
        try scene.add("acme/api@v0.5.1", state, reason)
        guard let why else {
            #expect(scene.api.locks().isEmpty)
            return
        }
        let locks = scene.api.locks()
        #expect(locks.count == 1 && locks[0].hasPrefix("Waits for acme/api@v0.5.1: \(why)"), "\(locks)")
        #expect(scene.api.card["headline"] == "Waiting for acme/api@v0.5.1")
        #expect(scene.api.card.list("steps")[0]["text"] == "behind acme/api@v0.5.1")
        #expect(scene.api.card["waits_on_you"] == .null)
        #expect(try await scene.api.approve("tag")["approved"] == false)
        #expect(scene.api.pushes.isEmpty)
    }

    @Test func aFailureIsFreeOnceTheOperatorChoseTheNextVersion() async throws {
        let scene = try await LaneScene()
        try scene.add("acme/api@v0.5.1", .deployFailed)
        #expect(scene.api.locks().count == 1)
        let card = try scene.api.service.get(["release": "acme/api@v0.5.1"]).release["card"]?.objectValue
        let choice = try #require(card?["approvals"]?.objectValue?.list("choices").first { $0["kind"] == "next_version" }?["id"])
        _ = try await scene.api.service.choose(["release": "acme/api@v0.5.1", "id": choice])
        #expect(scene.api.locks().isEmpty)
    }

    /// A hotfix that was planned later and tagged first, and another thing the
    /// repo tags, say nothing about the failure: its card goes on asking.
    @Test(arguments: ["acme/api@v0.5.2", "acme/api@web-v9.0.0"])
    func aFailureThatHoldsTheLaneIsAskedAbout(_ other: String) async throws {
        let scene = try await LaneScene()
        try scene.add("acme/api@v0.5.1", .deployFailed)
        func card() throws -> [String: JSONValue] {
            try #require(try scene.api.service.get(["release": "acme/api@v0.5.1"]).release["card"]?.objectValue)
        }
        let alone = try card()
        try scene.add(other, .live, created: -1800)
        // The other series is tagged after it, and the hotfix before.
        if other.hasSuffix("v0.5.2") { try scene.change(other) { $0.watch?.tag?.seenAt = scene.now.addingTimeInterval(-7200) } }
        #expect(try card()["waits_on_you"]?.objectValue?["text"] == "The deploy failed. Decide how to go on")
        #expect(try card() == alone && alone["finished"] == false)
        #expect(scene.api.locks() == ["Waits for acme/api@v0.5.1: it failed, and you haven't chosen how to go on"])

        // One that was tagged after it took over.
        try scene.add("acme/api@v0.5.3", .live, created: -600)
        #expect(try card()["waits_on_you"] == .null && card()["finished"] == true && scene.api.locks().isEmpty)
    }

    /// Only its card can free the lane, so it is listed when no session has it.
    @Test func aReleaseWithoutASessionIsListedWhileOthersWaitForIt() async throws {
        let scene = try await LaneScene()
        try scene.add("acme/api@v0.5.1", .deployFailed)
        try scene.add("acme/api@v0.5.0", .live, created: -7200)
        func row() -> [String: JSONValue]? {
            scene.api.service.sessionsJSON().arrayValue?.compactMap(\.objectValue).first { $0["id"] == "acme/api@v0.5.1" }
        }
        #expect(row()?["session_id"] == .null && row()?["holds_lane"] == true)
        #expect(row()?["waits_on_you"]?.objectValue?["text"] == "The deploy failed. Decide how to go on")
        #expect(scene.api.service.sessionsJSON().arrayValue?.contains { $0.objectValue?["id"] == "acme/api@v0.5.0" } == false)

        // Someone has to write the roll-back.
        let release: JSONValue = "acme/api@v0.5.1"
        func choose(_ kind: JSONValue) async throws {
            let card = try scene.api.service.get(["release": release]).release["card"]?.objectValue
            let choice = try #require(card?["approvals"]?.objectValue?.list("choices").first { $0["kind"] == kind }?["id"])
            _ = try await scene.api.service.choose(["release": release, "id": choice])
        }
        try await choose("rollback")
        let told = scene.api.service.pendingMessages().first { $0.release == "acme/api@v0.5.1" }
        #expect(told?.session == nil && told?.holdsLane == true && told?.message.text.contains("Work out the exact commands") == true)
        try await choose("next_version")
        #expect(row() == nil && scene.api.locks().isEmpty)
    }

    /// In every state, with every company: a release that others wait for isn't
    /// finished, and one that holds for the operator's answer asks for it.
    @Test func whatHoldsTheLaneIsNeverFinishedAndAsks() async throws {
        let scene = try await LaneScene(), now = scene.now, since = now.addingTimeInterval(-2 * 24 * 3600)
        func release(
            _ version: String, planned: TimeInterval, tagged: TimeInterval, _ watch: ReleaseWatch.State, _ reason: ReleaseWatch.Reason? = nil
        ) throws -> ReleaseRecord {
            let commit = String(repeating: "c", count: 40)
            var record = ReleaseRecord(
                id: try ReleaseID("acme/api@\(version)"), commit: commit, createdAt: since.addingTimeInterval(planned), since: "v0",
                sinceCommit: commit, changes: [])
            record.watch = ReleaseWatch(at: since, state: watch, reason: reason, detail: "")
            record.watch?.tag = .init(commit: commit, seenAt: since.addingTimeInterval(tagged))
            return record
        }
        let company = [
            "alone": nil, "a hotfix": try release("v0.5.2", planned: 60, tagged: -60, .live),
            "another series": try release("web-v9.0.0", planned: 60, tagged: 60, .live),
            "a later one": try release("v0.5.2", planned: 60, tagged: 60, .live),
        ]
        let states = ReleaseWatch.State.allCases.filter { $0 != .cantTell }.map { ($0, ReleaseWatch.Reason?.none) }
            + ReleaseWatch.Reason.allCases.map { (.cantTell, $0) }
        let endings = ["", "closed", "replaced", "rolled back", "roll-back failed", "being rolled back"]
        let choices = [nil] + ReleaseChoice.Kind.allCases.filter { $0 != .keep }
        var asked = 0
        scene.api.store.transaction { store in
            for (state, reason) in states { for (name, other) in company { for ending in endings { for choice in choices {
                var record = try! release("v0.5.1", planned: 0, tagged: 0, state, reason)
                switch ending {
                case "closed": record.closed = ReleaseClosed(at: since.addingTimeInterval(60), by: "Sam Doe", reason: "x")
                case "replaced": record.replaced = ReleaseReplaced(by: "acme/api@v0.5.2", at: since.addingTimeInterval(60))
                case "being rolled back":
                    record.approvals = [ReleaseApproval(
                        id: "rollback-1", kind: .rollback, by: "Sam Doe", at: since.addingTimeInterval(60), commit: record.commit,
                        recipeVersion: 1, items: [])]
                case "": break
                default:
                    var action = ReleaseAction(id: "a1", kind: ReleaseAction.rollback, approval: nil, startedAt: since.addingTimeInterval(60))
                    action.finishedAt = since.addingTimeInterval(90)
                    action.outcome = ending == "rolled back" ? "done" : "failed"
                    record.actions = [action]
                }
                if let choice { record.choices = [ReleaseChoice(id: "c", kind: choice, by: "Sam Doe", at: now.addingTimeInterval(-60), since: since)] }

                let records = [record] + [other].compactMap { $0 }
                let lane = ReleaseLane(store, read: (records, []), now: now)
                let next = try! release("v0.7.0", planned: 90, tagged: 0, .planned)
                let isHeld = lane.locks(for: next).contains { $0.id == record.id }
                let approvals = ReleaseRPC.approvals(record, in: store, among: records, recipe: nil, lane: lane, now: now)
                let card = ReleaseCard(
                    record, recipe: nil, waitsFor: [], freedAt: nil, others: records.filter { $0.id != record.id },
                    approvals: approvals, now: now)
                let what = "\(state) \(reason.map(\.rawValue) ?? "") \(ending), \(name), chose \(choice?.rawValue ?? "nothing")"
                guard isHeld else { continue }
                #expect(!card.finished, "\(what)")
                // Chosen: the session writes the commands, or Crow looks on.
                guard [.failed, .unclear, .halfRolledBack].contains(approvals.stage), choice != .rollback, choice != .wait else { continue }
                #expect(card.waits != nil, "\(what)")
                #expect(!approvals.choices.isEmpty, "\(what)")
                asked += 1
            } } } }
        }
        #expect(asked > 50)
    }

    /// While the earlier one is in Test, the next is tagged and takes its tests.
    @Test func theNextReleaseReplacesOneInTest() async throws {
        let scene = try await LaneScene()
        try scene.add("acme/api@v0.5.1", .live) { record in
            var done = ReleaseTest(id: "t1", title: "It answers"), open = ReleaseTest(id: "t2", title: "Buy a plan")
            done.result = "passed"
            open.effects = [.spends]
            record.tests = [done, open]
        }
        #expect(scene.api.locks().isEmpty)
        try scene.change("acme/api@v0.6.0") { record in
            record.watch = ReleaseWatch(at: scene.now, state: .tagged, detail: "")
            record.watch?.tag = .init(commit: record.commit, seenAt: scene.now)
        }
        try scene.api.store.transaction { try ReleaseHandOn.run(ReleaseID("acme/api@v0.6.0"), in: $0, now: scene.now) }

        let old = try scene.record("acme/api@v0.5.1"), new = try scene.record("acme/api@v0.6.0")
        #expect(old.replaced?.by == new.id && old.openTests.isEmpty && old.tests[0].movedTo == nil)
        #expect(new.openTests.map(\.title) == ["Buy a plan"] && new.openTests[0].from == old.id && new.openTests[0].effects == [.spends])
        let card = try scene.api.service.get(["release": "acme/api@v0.5.1"]).release["card"]?.objectValue
        #expect(card?["headline"] == "Replaced by v0.6.0" && card?["finished"] == true)
        #expect(card?.list("steps")[3]["text"] == "1 test moved to v0.6.0")
    }

    /// The watcher does that when it sees the tag, whoever pushed it.
    @Test func theWatcherHandsTheTestsOnWhenItSeesTheTag() async throws {
        let github = ReleaseWatchFixture()
        try github.plan(ReleaseWatchFixture.deployRecipe)
        let before = try github.anotherRelease("v0.5.9", state: .live)
        try github.store.transaction { store in
            var record = try store.record(before)!
            record.tests = [ReleaseTest(id: "t1", title: "Buy a plan")]
            try store.save(record)
        }
        github.wait(minutes: 5)
        github.tag = ReleaseWatchFixture.planned
        await github.watcher(handsOn: false).look(github.id)
        #expect(github.record.tests.isEmpty)
        github.runs = [github.deployRun((status: "in_progress", conclusion: nil, ran: true), done: false)]
        await github.watcher(handsOn: true).look(github.id)
        #expect(github.record.openTests.map(\.title) == ["Buy a plan"])
    }

    // MARK: Two repos

    @Test func reposOfOneLaneDeployOneAtATime() async throws {
        let scene = try await LaneScene()
        try scene.setRecipe("acme/web", lane: "acme-prod")
        try scene.add("acme/web@v2.0.0", .running)
        #expect(scene.api.locks() == ["Waits for acme/web@v2.0.0: it is deploying"])
        #expect(scene.api.card["headline"] == "Waiting for acme/web@v2.0.0")
        // Its recipe names another lane during the deploy: that frees nothing.
        try scene.setRecipe("acme/web", lane: "elsewhere")
        #expect(scene.api.locks().count == 1)
        try scene.change("acme/web@v2.0.0") { $0.watch?.move(to: .live, detail: "", at: scene.now) }
        #expect(scene.api.locks().isEmpty)
    }

    @Test func aRepoOutsideTheLaneHoldsNothing() async throws {
        let scene = try await LaneScene()
        try scene.setRecipe("acme/web", lane: "elsewhere")
        try scene.add("acme/web@v2.0.0", .running)
        #expect(scene.api.locks().isEmpty)
    }

    /// Both are approved at the same moment. One counts down, and the other is
    /// told which one it waits for.
    @Test func twoReposApprovedAtTheSameMomentDontBothDeploy() async throws {
        for _ in 0..<5 {
            let scene = try await LaneScene()
            try scene.setRecipe("acme/web", lane: "acme-prod")
            try scene.add("acme/web@v2.0.0")
            scene.api.blocking = true
            async let one = scene.approveTag(of: ApprovalFixture.release)
            async let two = scene.approveTag(of: LaneScene.web)
            let answers = try await [one, two]
            #expect(answers.filter { $0["approved"] == true }.count == 1)
            let refused = try #require(answers.first { $0["approved"] == false })
            let won = answers[0]["approved"] == true ? "acme/api@v0.6.0" : "acme/web@v2.0.0"
            #expect(refused.strings("difference") == ["Waits for \(won): it is being tagged"])
            #expect([try scene.record("acme/api@v0.6.0"), try scene.record("acme/web@v2.0.0")].filter { $0.countingTag != nil }.count == 1)
            await scene.api.restart()
        }
    }

    /// Another release got into the lane during the ten seconds.
    @Test func theLastLookBeforeThePushSeesTheLane() async throws {
        let scene = try await LaneScene()
        try scene.setRecipe("acme/web", lane: "acme-prod")
        scene.api.blocking = true
        try await scene.api.approve("tag")
        try await scene.api.counting()
        try scene.add("acme/web@v2.0.0", .running)
        scene.api.letGo()
        await scene.api.tagger.idle()
        #expect(scene.api.pushes.isEmpty)
        #expect(scene.api.note?.contains("Waits for acme/web@v2.0.0") == true)
    }

    @Test func aRestartKeepsTheLaneLocked() async throws {
        let scene = try await LaneScene()
        try scene.setRecipe("acme/web", lane: "acme-prod")
        try scene.add("acme/web@v2.0.0", .deployFailed)
        let before = scene.api.locks()
        await scene.api.restart()
        #expect(scene.api.locks() == before && before.count == 1)
        #expect(try await scene.api.approve("tag")["approved"] == false)

        // Also while its failed jobs run again, when Crow doesn't know how
        // that went.
        try scene.change("acme/web@v2.0.0") { record in
            record.run = ReleaseRun(id: 7, url: "https://github.com/acme/web/actions/runs/7", status: "completed", readAt: scene.now)
            var action = ReleaseAction(id: "a1", kind: ReleaseAction.rerun, approval: "rerun-1", startedAt: scene.now)
            action.run = 7
            action.attempt = 1
            record.actions = [action]
        }
        await scene.api.restart()
        #expect(scene.api.locks() == ["Waits for acme/web@v2.0.0: its failed jobs are being run again"])
    }

    @Test func aRecordThatCantBeReadHolds() async throws {
        let scene = try await LaneScene()
        try scene.setRecipe("acme/web", lane: "acme-prod")
        let id = try scene.add("acme/web@v2.0.0", .live)
        try Data("{".utf8).write(to: scene.api.store.recordURL(id))
        #expect(scene.api.locks().first?.contains("its record can't be read") == true)
        #expect(scene.api.locks().first?.contains("acme/web@v2.0.0") == true)
    }

    /// Releases that are over cost next to nothing, however many there are.
    /// It took most of a minute when each was compared with every other.
    @Test func aLongHistoryIsListedFast() async throws {
        let scene = try await LaneScene()
        for number in 0..<200 {
            try scene.add("acme/api@v0.4.\(number)", number % 3 == 0 ? .deployFailed : .live, created: Double(number) * 60 - 90_000) {
                $0.session = "5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21"
            }
        }
        let clock = ContinuousClock()
        let took = clock.measure { _ = scene.api.service.sessionsJSON() }
        #expect(took < .seconds(10), "\(took)")
        // Each failure is answered by the later ones.
        #expect(scene.api.locks().isEmpty)
    }

    /// It is run again, or rolled back, where it was deployed, whatever the
    /// recipe says since. The new tag goes where the recipe says now.
    @Test(arguments: ["elsewhere", "between", "unreadable"])
    func aRecipeThatChangesFreesNothingForTheOneThatFailed(_ change: String) async throws {
        let scene = try await LaneScene()
        try scene.setRecipe("acme/web", lane: "acme-prod")
        try scene.add("acme/web@v2.0.0", .running)
        // Planned with another lane: the shared one is named only in between.
        if change == "between" { try scene.setRecipe("acme/api", lane: "before") }
        try scene.add("acme/api@v0.5.1", .deployFailed) { record in
            record.run = ReleaseRun(id: 7, url: "https://github.com/acme/api/actions/runs/7", status: "completed", readAt: scene.now)
            record.run?.conclusion = "failure"
            record.rollback = ReleaseRollback(commands: ["./back"], note: nil, at: scene.now, session: nil)
        }
        func locks() throws -> [[String]] {
            let card = try scene.api.service.get(["release": "acme/api@v0.5.1"]).release["card"]?.objectValue
            let offers = card?["approvals"]?.objectValue?.list("offers") ?? []
            return ["rerun", "rollback"].map { kind in offers.first { $0["kind"] == .string(kind) }?.strings("locks") ?? ["none offered"] }
        }
        if change == "between" { try scene.setRecipe("acme/api", lane: "acme-prod") }
        let held = ["Waits for acme/web@v2.0.0: it is deploying"]
        #expect(try locks() == [held, held])
        switch change {
        case "unreadable":
            try Data("{".utf8).write(to: scene.api.store.recipeURL("acme/api"))
        default: try scene.setRecipe("acme/api", lane: "elsewhere")
        }
        #expect(try locks() == [held, held])
        if change != "unreadable" { #expect(!scene.api.locks().contains(held[0])) }
    }

    // MARK: Order and hours

    @Test func aLinkedReleaseWaitsUntilTheOneBeforeItIsLive() async throws {
        let scene = try await LaneScene()
        try scene.setRecipe("acme/web", lane: "elsewhere")
        try scene.add("acme/web@v2.0.0", .running)
        _ = try scene.api.service.order(["release": ApprovalFixture.release, "after": LaneScene.web])
        #expect(scene.api.locks() == ["Waits: acme/web@v2.0.0 isn't live yet"])
        try scene.change("acme/web@v2.0.0") { record in
            record.watch?.move(to: .live, detail: "", at: scene.now)
            record.live = ReleaseLive(at: scene.now, evidence: "")
        }
        #expect(scene.api.locks().isEmpty)
        // Rolled back, it isn't live any more.
        try scene.change("acme/web@v2.0.0") { record in
            var action = ReleaseAction(id: "a1", kind: ReleaseAction.rollback, approval: nil, startedAt: scene.now)
            action.outcome = "done"
            record.actions = [action]
        }
        #expect(scene.api.locks() == ["Waits: acme/web@v2.0.0 was rolled back"])
    }

    @Test func aPlanCanSetHoursWhenNothingMayBeTagged() async throws {
        let scene = try await LaneScene()
        func plan(_ hours: [String]) async throws {
            _ = try await scene.api.service.plan(["release": ApprovalFixture.release, "no_tag": .array(hours.map(JSONValue.string))])
        }
        try await plan(["00:00-24:00"])
        #expect(scene.api.locks().count == 1 && scene.api.locks()[0].contains("allows no tag now: 00:00-24:00"))
        #expect(scene.api.card["headline"] == "Not to be tagged at this hour")
        // Planning again keeps them.
        _ = try await scene.api.service.plan(["release": ApprovalFixture.release])
        #expect(scene.api.locks().count == 1)
        try await plan(["none"])
        #expect(scene.api.locks().isEmpty && scene.api.record.noTag == nil)
        #expect(await refusal { try await plan(["at night"]) }.contains("isn't hours"))
    }

    @Test(arguments: [
        // 2026-06-05 is a Friday.
        ("22:00-06:00", "2026-06-05T23:30:00Z", true), ("22:00-06:00", "2026-06-05T05:59:00Z", true),
        ("22:00-06:00", "2026-06-05T06:00:00Z", false), ("22:00-06:00", "2026-06-05T21:59:00Z", false),
        ("fri 16:00-24:00", "2026-06-05T16:00:00Z", true), ("fri 16:00-24:00", "2026-06-06T00:00:00Z", false),
        ("fri 22:00-02:00", "2026-06-06T01:00:00Z", true), ("fri 22:00-02:00", "2026-06-05T01:00:00Z", false),
        ("sat,sun 00:00-24:00", "2026-06-07T12:00:00Z", true), ("sat,sun 00:00-24:00", "2026-06-05T12:00:00Z", false),
    ])
    func theHoursHoldAsWritten(_ hours: String, _ at: String, _ isLocked: Bool) throws {
        let date = try #require(SharedISO8601.plain.date(from: at))
        #expect((ReleaseNoTagHours(windows: [hours], timeZone: "UTC").lock(at: date) != nil) == isLocked)
    }

    @Test(arguments: ["", "22:00", "22-06", "25:00-26:00", "10:00-10:00", "24:00-02:00", "someday 10:00-11:00", "mon 10:00-11:00 x"])
    func hoursThatMakeNoSenseAreRefusedAndLock(_ hours: String) {
        #expect(throws: ReleaseError.self) { _ = try ReleaseNoTagHours.Window(hours) }
        #expect(ReleaseNoTagHours(windows: [hours], timeZone: "UTC").lock(at: Date()) != nil)
    }
}
