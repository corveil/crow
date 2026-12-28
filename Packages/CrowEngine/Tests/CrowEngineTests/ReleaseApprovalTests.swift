import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// Approving on a release's card (crow#2018, ADR 0046).
/// One at a time: each test runs git many times, and dozens at once starve the
/// tests that measure time.
@Suite(.serialized) struct ReleaseApprovalTests {
    private typealias Fixture = ApprovalFixture

    // MARK: The flag

    @Test func withTheTrialOffTheCardHasNoApprovalsAndNoneIsTaken() async throws {
        let fixture = try await Fixture()
        let offer = try #require(fixture.offer("recipe"))
        fixture.on = false
        #expect(fixture.card["approvals"] == nil)
        #expect(fixture.card["headline"] == "Ready to tag")
        #expect(await refusal { try await fixture.approve(offer) }.contains("crow flag on release.approvals"))
        #expect(await refusal { _ = try await fixture.service.stop(["release": Fixture.release, "stopped": true]) }.contains("trial"))
        #expect(await refusal { _ = try await fixture.service.cancelTag(["release": Fixture.release, "id": "tag-1"]) }.contains("trial"))
        #expect(fixture.record.approvals.isEmpty && fixture.record.neededSchema == 1)
    }

    @Test func theTrialIsRegisteredAndOffByDefault() {
        #expect(ExperimentRegistry.all.contains(.releaseApprovals))
        #expect(ExperimentRegistry.problems(in: ExperimentRegistry.all).isEmpty)
        #expect(!ExperimentFlags.isOn(.releaseApprovals, in: AppConfig()))
    }

    // MARK: What is recorded

    @Test func approvingTheRecipePutsItInForceAndSaysWhoWhenAndWhat() async throws {
        let fixture = try await Fixture()
        #expect(fixture.card["headline"] == "Waiting for your approval")
        #expect(fixture.locks() == ["The recipe isn't approved"])
        let answer = try await fixture.approve("recipe")
        #expect(answer["approved"] == true && answer["already"] == false)

        let approval = try #require(fixture.record.approvals.first)
        #expect(approval.id == "recipe-1" && approval.by == "T" && approval.at == fixture.repo.now)
        #expect(approval.recipeVersion == 1 && approval.commit == fixture.record.commit)
        #expect(approval.items.contains("The tag starts deploy.yml: Builds and deploys"))
        #expect(approval.items.contains("The job 'Deploy to production' of deploy.yml deploys it to acme-prod"))
        #expect(approval.shown?.changes.count == 3)
        let recipe = try fixture.service.recipe(["repo": "acme/api"])
        #expect(recipe["status"] == "approved" && recipe["approved"]?.objectValue?["by"] == "T")
        #expect(fixture.locks().isEmpty && fixture.card["headline"] == "Ready to tag")
        #expect(fixture.offer("recipe") == nil)
    }

    @Test func aChangedRecipeIsADraftAgain() async throws {
        let fixture = try await Fixture()
        try await fixture.ready()
        let changed = Fixture.recipe.replacingOccurrences(of: "Builds and deploys", with: "Deploys")
        _ = try fixture.service.setRecipe(["repo": "acme/api", "recipe": try JSONDecoder().decode(JSONValue.self, from: Data(changed.utf8))])
        #expect(fixture.locks() == ["The recipe isn't approved"])
        #expect(fixture.offerIDs.contains("recipe-2"))
    }

    @Test func readsCoverWhatTheyNamedAndACheckAddedLaterIsAskedAgain() async throws {
        let fixture = try await Fixture()
        try fixture.note("test", "The new version answers", "open", effects: ["none"], does: "Reads /version")
        let items = try #require(fixture.offer("reads")?["shown"]?.objectValue?.strings("items"))
        #expect(items == ["Read https://api.example.test/version", "The new version answers: Reads /version"])
        try await fixture.approve("reads")
        #expect(fixture.offer("reads") == nil)
        #expect(fixture.shown.list("reads").map { $0["approval"] } == ["reads-1"])
        #expect(fixture.shown.list("tests").map { $0["approval"] } == ["reads-1"])

        _ = try fixture.service.addRead(["release": Fixture.release, "check": "Read the task count"])
        #expect(fixture.offer("reads")?["id"] == "reads-2")
        #expect(fixture.offer("reads")?["shown"]?.objectValue?.strings("items") == ["Read the task count"])
        #expect(fixture.shown.list("reads").map { $0["approval"] } == ["reads-1", .null])
    }

    @Test func aTestThatChangesSomethingIsApprovedByWhatItDoes() async throws {
        let fixture = try await Fixture()
        try fixture.note("test", "Buy a plan", "open", effects: ["writes", "spends"], does: "Buys the cheapest plan")
        try fixture.note("test", "Who knows", "open")
        #expect(fixture.offer("tests")?["shown"]?.objectValue?.strings("items") == [
            "Buy a plan: Buys the cheapest plan [writes data, spends money]", "Who knows [nobody said what it changes]",
        ])
        try await fixture.approve("tests")
        // It does something else now, so nobody approved it.
        try fixture.note("test", "Buy a plan", "open", effects: ["writes", "spends", "reaches_people"], does: "Buys and mails a receipt")
        #expect(fixture.offer("tests")?["id"] == "tests-2")

        try fixture.note("test", "Who knows", "passed")
        try fixture.note("test", "Buy a plan", "passed")
        let tests = fixture.record.tests
        #expect(tests.first { $0.title == "Who knows" }?.approval == "tests-1")
        let bought = try #require(tests.first { $0.title == "Buy a plan" })
        #expect(bought.approval == nil && bought.unapproved == true)
        #expect(bought.does == "Buys and mails a receipt", "a result alone leaves what it does")
    }

    @Test func aTestThatChangesSomethingNeedsAnotherApprovalToRunAgain() async throws {
        let fixture = try await Fixture()
        try fixture.note("test", "Buy a plan", "open", effects: ["spends"], does: "Buys the cheapest plan")
        try fixture.note("test", "The page loads", "open", effects: ["none"])
        try await fixture.approve("tests")
        try await fixture.approve("reads")
        func tests() -> [JSONValue?] { fixture.shown.list("tests").map { $0["approval"] } }
        func given() -> JSONValue? { fixture.approvals.list("given").first { $0["id"] == "tests-1" }?["state"] }
        #expect(tests() == ["tests-1", "reads-1"] && given() == "In force")
        // Not run, so not used.
        try fixture.note("test", "Buy a plan", "skipped")
        try fixture.note("test", "Buy a plan", "failed")
        #expect(given() == "Used")
        // The same run, with its result put right.
        try fixture.note("test", "Buy a plan", "passed")
        #expect(fixture.record.tests[0].approval == "tests-1" && fixture.record.tests[0].unapproved == nil)
        for name in ["Buy a plan", "The page loads"] { try fixture.note("test", name, "open") }
        #expect(tests() == [.null, "reads-1"], "a check that only reads may run again")
        #expect(fixture.offer("tests")?["id"] == "tests-2")
        // Taking it off the list and putting it back doesn't help either.
        _ = try fixture.service.note(["release": Fixture.release, "kind": "test", "name": "Buy a plan", "remove": true])
        try fixture.note("test", "Buy a plan", "passed", effects: ["spends"], does: "Buys the cheapest plan")
        #expect(fixture.record.tests.last?.unapproved == true)
    }

    @Test func aFindingIsFiledUnderAnApprovalOfItsWords() async throws {
        let fixture = try await Fixture()
        try fixture.note("finding", "The total is off by a cent", "open", "File it in acme/web")
        try fixture.note("finding", "The page is slow", "open")
        try await fixture.approve("filing")
        // Its session may be gone by then: someone has to file it all the same.
        #expect(fixture.record.messages?.last?.must == true)
        try fixture.note("finding", "The total is off by a cent", "filed")
        try fixture.note("finding", "Found later", "filed")
        let findings = try #require(fixture.record.findings)
        #expect(findings.map(\.id) == ["f1", "f2", "f3"])
        #expect(findings[0].approval == "filing-1" && findings[0].note == "File it in acme/web" && findings[0].filedAt != nil)
        #expect(findings[1].filedAt == nil)
        #expect(findings[2].unapproved == true)
    }

    @Test func eachApprovalTellsTheSessionOnce() async throws {
        let fixture = try await Fixture()
        try await fixture.approve("reads")
        let first = try #require(fixture.service.pendingMessages().first)
        #expect(first.session?.uuidString == Fixture.session && first.release == "acme/api@v0.6.0")
        #expect(first.message.text.contains("- Read https://api.example.test/version"))
        #expect(first.message.text.contains("crow release show --release acme/api@v0.6.0"))
        #expect(fixture.shown["messages"] == nil)

        await fixture.restart()
        #expect(fixture.service.pendingMessages().map(\.message.id) == [first.message.id])
        fixture.service.renewMessage(first.release, first.message.id)
        let renewed = try #require(fixture.service.pendingMessages().first)
        #expect(renewed.message.id != first.message.id && renewed.message.text == first.message.text)
        fixture.service.messageDone(first.release, renewed.message.id)
        #expect(fixture.service.pendingMessages().isEmpty && fixture.record.messages == nil)
    }

    // MARK: Once

    @Test func aSecondClickShowsTheFirstOnesState() async throws {
        let fixture = try await Fixture()
        let offer = try #require(fixture.offer("reads"))
        try await fixture.approve(offer)
        fixture.repo.now += 60
        let second = try await fixture.approve(offer)
        #expect(second["approved"] == false && second["already"] == true && second["refused"] == .null)
        #expect(second["approval"]?.objectValue?["state"] == "In force")
        #expect(second["approval"]?.objectValue?["at"] == .string(SharedISO8601.plain.string(from: fixture.repo.now - 60)))
        #expect(fixture.record.approvals.count == 1)
    }

    @Test func twoDevicesAtTheSameMomentGiveOneApproval() async throws {
        let fixture = try await Fixture()
        let offer = try #require(fixture.offer("recipe"))
        let answers = try await withThrowingTaskGroup(of: [String: JSONValue].self) { group in
            for _ in 0..<8 { group.addTask { try await fixture.approve(offer) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(answers.count { $0["approved"] == true } == 1)
        #expect(answers.count { $0["already"] == true } == 7)
        #expect(fixture.record.approvals.count == 1)
    }

    @Test func aRecipeApprovedOnAnotherReleasesCardIsAlreadyApproved() async throws {
        let fixture = try await Fixture()
        let offer = try #require(fixture.offer("recipe"))
        _ = try await fixture.service.plan(["release": "acme/api@v0.7.0"])
        let other = try fixture.service.get(["release": "acme/api@v0.7.0"]).release["card"]?.objectValue?["approvals"]?.objectValue
        _ = try await fixture.service.approve([
            "release": "acme/api@v0.7.0", "id": "recipe-1", "shown": try #require(other?.list("offers").first?["shown"])])
        #expect(try await fixture.approve(offer)["already"] == true)
        #expect(fixture.record.approvals.isEmpty)
        #expect(fixture.locks().isEmpty)
    }

    // MARK: A stale card

    @Test(arguments: ["check", "risk", "recipe", "commit", "item"])
    func anApprovalOfWhatChangedIsRefusedWithTheDifference(_ what: String) async throws {
        let fixture = try await Fixture()
        try fixture.note("risk", "12", nil, "It rewrites every row")
        let offer = try #require(fixture.offer("reads"))
        let expected: String
        switch what {
        case "check":
            try fixture.note("check", "CI on the commit", "failed")
            expected = "New check: CI on the commit: failed"
        case "risk":
            try fixture.note("risk", "12", nil, "It locks the table")
            expected = "New risk: #12 (It locks the table)"
        case "recipe":
            let changed = Fixture.recipe.replacingOccurrences(of: "Builds and deploys", with: "Deploys")
            _ = try fixture.service.setRecipe(["repo": "acme/api", "recipe": try JSONDecoder().decode(JSONValue.self, from: Data(changed.utf8))])
            expected = "The recipe was version 1, and is now version 2"
        case "commit":
            try await fixture.repo.commit("One more (#13)")
            try await fixture.repo.push()
            _ = try await fixture.service.plan(["release": Fixture.release, "commit": "main", "move": true])
            expected = "New change: #13 PR 13"
        default:
            _ = try fixture.service.addRead(["release": Fixture.release, "check": "Read the logs"])
            expected = "New step: Read the logs"
        }
        let before = fixture.record
        let answer = try await fixture.approve(offer)
        #expect(answer["approved"] == false && answer["already"] == false)
        #expect(answer["refused"]?.stringValue?.contains("nothing was approved") == true)
        #expect(answer.strings("difference").contains(expected), "\(answer.strings("difference"))")
        #expect(fixture.record == before)
        // The card as it is now can be approved.
        #expect(try await fixture.approve("reads")["approved"] == true)
    }

    @Test func anApprovalWithoutWhatTheCardShowedIsRefused() async throws {
        let fixture = try await Fixture()
        for shown: JSONValue in [.null, "yes", [:], ["commit": .string(fixture.record.commit)]] {
            let words = await refusal {
                _ = try await fixture.service.approve(["release": Fixture.release, "id": "recipe-1", "shown": shown])
            }
            #expect(words.contains("what the card showed"))
        }
        #expect(fixture.record.approvals.isEmpty)
    }

    @Test func somethingTheCardDoesntOfferIsRefused() async throws {
        let fixture = try await Fixture()
        var offer = try #require(fixture.offer("reads"))
        offer["id"] = "filing-1"
        #expect(try await fixture.approve(offer)["refused"]?.stringValue?.contains("no longer offers") == true)
        #expect(fixture.record.approvals.isEmpty)
    }

    // MARK: Locks

    @Test func eachThingThatLocksTheTagSaysWhy() async throws {
        let fixture = try await Fixture(checked: false)
        #expect(fixture.locks() == ["The recipe isn't approved", "No checks yet"])
        try await fixture.ready()
        try fixture.note("check", "CI", "failed")
        #expect(fixture.locks() == ["A check failed: CI"])
        try fixture.note("check", "CI", "passed")
        #expect(fixture.locks().isEmpty)
        _ = try fixture.service.hold(["release": Fixture.release, "reason": "Not on a Friday", "change": "12"])
        _ = try fixture.service.ask(["release": Fixture.release, "question": "Before tax?"])
        try fixture.note("baseline", "CPU", "missing")
        #expect(fixture.locks() == ["On hold (#12): Not on a Friday", "Not answered: Before tax?", "A baseline to take: CPU"])
        let refused = try await fixture.approve("tag")
        #expect(refused["approved"] == false && refused.strings("difference") == fixture.locks())
        #expect(fixture.record.approvals.map(\.kind) == ["recipe"] && fixture.pushes.isEmpty)
    }

    @Test func aChangeNobodyDecidedAboutDoesntLockTheTag() async throws {
        let fixture = try await Fixture()
        try await fixture.ready()
        #expect(fixture.record.changes.count == 3 && fixture.record.notes?.contains { $0.kind == .risk } == false)
        #expect(fixture.locks().isEmpty)
    }

    @Test func withoutARecipeTheTagIsLocked() async throws {
        let fixture = try await Fixture(recipe: nil)
        #expect(fixture.locks() == ["acme/api has no recipe that Crow can read"])
        #expect(fixture.offer("recipe") == nil)
    }

    @Test func aReleaseItWaitsForLocksTheTag() async throws {
        let fixture = try await Fixture()
        try await fixture.ready()
        _ = try await fixture.service.plan(["release": "acme/api@v0.5.9"])
        _ = try fixture.service.order(["release": Fixture.release, "after": "acme/api@v0.5.9"])
        #expect(fixture.locks() == ["Waits: acme/api@v0.5.9 isn't live yet"])
    }

    @Test func aRepoInTheSameLaneIsAWarningAndNoLock() async throws {
        let fixture = try await Fixture()
        try await fixture.ready()
        _ = try fixture.service.setRecipe(["repo": "acme/web", "recipe": try JSONDecoder().decode(JSONValue.self, from: Data(Fixture.recipe.utf8))])
        #expect(fixture.offer("tag")?.strings("warnings").first?.contains("acme/web deploys to acme-prod too") == true)
        #expect(fixture.locks().isEmpty)
    }

    // MARK: Stopping

    @Test func stoppingEndsTheApprovalsAndTakingItBackDoesntReturnThem() async throws {
        let fixture = try await Fixture()
        try await fixture.ready()
        try await fixture.approve("reads")
        _ = try await fixture.service.stop(["release": Fixture.release, "stopped": true])
        #expect(fixture.card["headline"] == "Stopped" && fixture.card["finished"] == true && fixture.card["waits_on_you"] == .null)
        #expect(fixture.offers.isEmpty)
        #expect(fixture.shown.list("reads")[0]["approval"] == .null)
        #expect(fixture.shown.list("blockers").map { $0["kind"] } == ["stopped"])
        #expect(await refusal { _ = try await fixture.service.plan(["release": Fixture.release]) }.contains("was stopped by T"))

        fixture.on = false
        #expect(fixture.card["headline"] == "Stopped", "a stop counts with the trial off too")
        fixture.on = true
        _ = try await fixture.service.stop(["release": Fixture.release, "stopped": false])
        #expect(fixture.offer("reads")?["id"] == "reads-2")
        // The recipe is the repo's, and stays approved.
        #expect(fixture.locks().isEmpty)
        #expect(fixture.record.approvals.first { $0.id == "reads-1" }?.ended?.by == "T")
    }

    @Test func aHoldFromTheCardLocksTheTagAndTellsTheSession() async throws {
        let fixture = try await Fixture()
        try await fixture.ready()
        _ = try fixture.service.holdFromCard(["release": Fixture.release, "reason": "Wait for legal", "change": "11"])
        #expect(fixture.locks() == ["On hold (#11): Wait for legal"])
        #expect(fixture.record.messages?.last?.text.contains("on hold for #11: Wait for legal") == true)
        _ = try fixture.service.clearFromCard(["release": Fixture.release, "id": "h1"])
        #expect(fixture.locks().isEmpty)
        #expect(fixture.record.messages?.last?.text.contains("ended the hold") == true)
    }

    // MARK: On disk

    /// A Crow from before this would drop the approvals when it saved.
    @Test func aRecordWithAnApprovalNeedsTheNewerSchema() async throws {
        let fixture = try await Fixture()
        func schema() throws -> Int? {
            let data = try Data(contentsOf: fixture.store.recordURL(try ReleaseID("acme/api@v0.6.0")))
            return try JSONDecoder().decode([String: JSONValue].self, from: data)["schema"]?.intValue
        }
        #expect(try schema() == 1)
        try await fixture.approve("reads")
        #expect(try schema() == 2)
        await fixture.restart()
        #expect(fixture.record.approvals.map(\.id) == ["reads-1"])
    }
}
