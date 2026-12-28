import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

private let day: Double = 24 * 60
private let api = "acme/api@v0.6.0"
private let errors = "Read the error log"
private let check = "case-1#1"

/// Releases that are live, on an invented clock, and the sessions Crow starts
/// for their later checks: none opens, and nothing reaches the network.
private final class Scene: @unchecked Sendable {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("release-schedule-\(UUID().uuidString)")
    let workspace = UUID()
    private(set) var store: ReleaseStore
    private(set) var service: ReleaseRPC!
    private(set) var schedule: ReleaseSchedule!

    private let lock = NSLock()
    private var _now = Date(timeIntervalSince1970: 1_780_000_000)
    private var _on = true
    private var _starts: [ReleaseSchedule.Start] = []
    private var _states: [UUID: ReleaseSchedule.SessionState] = [:]
    private var _problem: String?
    private var _noWorkspace: String?
    private var _tries = 0
    private var _duringStart: (@Sendable () async -> Void)?
    private var _workspaces: [String: UUID] = [:]

    var now: Date { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
    var on: Bool { get { lock.withLock { _on } } set { lock.withLock { _on = newValue } } }
    var starts: [ReleaseSchedule.Start] { lock.withLock { _starts } }
    /// Why no session can start.
    var problem: String? { get { lock.withLock { _problem } } set { lock.withLock { _problem = newValue } } }
    /// Why no workspace can be found.
    var noWorkspace: String? { get { lock.withLock { _noWorkspace } } set { lock.withLock { _noWorkspace = newValue } } }
    /// How often a session was to start, whether or not it did.
    var tries: Int { lock.withLock { _tries } }
    var duringStart: (@Sendable () async -> Void)? {
        get { lock.withLock { _duringStart } } set { lock.withLock { _duringStart = newValue } }
    }
    /// The workspace of a release, when it isn't `workspace`.
    var workspaces: [String: UUID] { get { lock.withLock { _workspaces } } set { lock.withLock { _workspaces = newValue } } }

    init() {
        store = ReleaseStore(directory: folder, log: { _ in })
        restart()
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// New ones on the same files: a restarted crowd.
    func restart() {
        store = ReleaseStore(directory: folder, log: { _ in })
        let isOn: @Sendable () -> Bool = { [weak self] in self?.on ?? false }
        let now: @Sendable () -> Date = { [weak self] in self?.now ?? .distantPast }
        service = ReleaseRPC(
            store: store, planner: ReleasePlanner(io: .init(clone: { _ in nil }, git: { _, _ in "" }, gh: { _ in "" })),
            approving: isOn, now: now)
        schedule = ReleaseSchedule(
            store: store,
            io: .init(
                workspace: { [weak self] record in
                    if let why = self?.noWorkspace { throw ReleaseError(why) }
                    return self?.workspaces[record.id] ?? self?.workspace ?? UUID()
                },
                start: { [weak self] start in try await self?.open(start) },
                state: { [weak self] id in self.map { scene in scene.lock.withLock { scene._states[id] ?? .gone } } ?? .gone }),
            isOn: isOn, now: now, log: { _ in })
    }

    private func open(_ start: ReleaseSchedule.Start) async throws {
        lock.withLock { _tries += 1 }
        await duringStart?()
        if let problem { throw ReleaseError(problem) }
        lock.withLock {
            _starts.append(start)
            _states[start.session] = .busy
        }
    }

    func set(_ state: ReleaseSchedule.SessionState, _ session: UUID? = nil) {
        lock.withLock { _states[session ?? _starts.last!.session] = state }
    }

    func look(after minutes: Double = 0) async {
        now = now.addingTimeInterval(minutes * 60)
        await schedule.tick()
    }

    /// Looks each minute, as crowd does.
    func pass(minutes: Int) async { for _ in 0..<minutes { await look(after: 1) } }

    // MARK: Releases

    /// A release that went live just now, with an approved test that only reads
    /// and a check a day later.
    @discardableResult
    func live(_ release: String = api, checks: [(name: String, days: Int)] = [(check, 1)], approved: Bool = true) async throws -> String {
        let id = try ReleaseID(release)
        try store.transaction { store in
            var record = ReleaseRecord(
                id: id, commit: ReleaseWatchFixture.planned, createdAt: now, since: "v0.5.9",
                sinceCommit: ReleaseWatchFixture.other, changes: [])
            Self.goLive(&record, now)
            try store.save(record)
        }
        try note("test", errors, "open", ["effects": .array(["none"]), "does": "Counts the errors in the log"], in: release)
        for (name, days) in checks { try later("open", ["when": .string("deploy+\(days)d"), "note": "No new errors"], name: name, in: release) }
        if approved { try await approve("reads", in: release) }
        return release
    }

    static func goLive(_ record: inout ReleaseRecord, _ now: Date) {
        record.watch = ReleaseWatch(at: now, state: .live, detail: "")
        record.watch?.tag = .init(commit: record.commit, seenAt: now)
        record.watch?.ended = true
        record.live = ReleaseLive(at: now, evidence: "", recipeVersion: 1)
    }

    func change(_ release: String = api, _ change: (inout ReleaseRecord) -> Void) throws {
        try store.transaction { store in
            var record = try store.record(ReleaseID(release))!
            change(&record)
            try store.save(record)
        }
    }

    func note(_ kind: String, _ name: String, _ result: String?, _ more: [String: JSONValue] = [:], in release: String = api) throws {
        var params = more
        params["release"] = .string(release)
        params["kind"] = .string(kind)
        params["name"] = .string(name)
        params["result"] = result.map(JSONValue.string)
        _ = try service.note(params)
    }

    func later(_ result: String?, _ more: [String: JSONValue] = [:], name: String = check, in release: String = api) throws {
        try note("later", name, result, result == "open" ? ["test": .string(errors)].merging(more) { $1 } : more, in: release)
    }

    func approve(_ kind: String, in release: String = api) async throws {
        let offer = try #require(card(release)["approvals"]?.objectValue?.list("offers").first { $0["kind"] == .string(kind) })
        let answer = try await service.approve([
            "release": .string(release), "id": try #require(offer["id"]), "shown": try #require(offer["shown"])])
        #expect(answer["approved"] == true)
    }

    @discardableResult
    func answer(_ answer: String, note: String? = nil, check id: String = "l1", in release: String = api) async throws -> String? {
        var params: [String: JSONValue] = ["release": .string(release), "id": .string(id), "answer": .string(answer)]
        params["note"] = note.map(JSONValue.string)
        return try await service.answerLater(params)["refused"]?.stringValue
    }

    func record(_ release: String = api) -> ReleaseRecord { store.transaction { try! $0.record(try! ReleaseID(release))! } }
    func card(_ release: String = api) -> [String: JSONValue] {
        try! service.get(["release": .string(release)]).release["card"]?.objectValue ?? [:]
    }
    /// The later checks as the card shows them.
    func shown(_ release: String = api) -> [[String: JSONValue]] { card(release).list("later") }
    func state(_ name: String = check, in release: String = api) -> String? {
        shown(release).first { $0["name"] == .string(name) }?["state"]?.stringValue
    }
    func waits(_ release: String = api) -> String? { card(release)["waits_on_you"]?.objectValue?["text"]?.stringValue }
    func headline(_ release: String = api) -> String? { card(release)["headline"]?.stringValue }
    var row: [String: JSONValue]? { service.sessionsJSON().arrayValue?.first?.objectValue }
}

@Suite("ReleaseSchedule: when a check is due (crow#2021)")
struct ReleaseScheduleTimeTests {
    @Test func aCheckStartsWhenItsTimeComesAndOnlyOnce() async throws {
        let scene = Scene()
        try await scene.live()
        #expect(scene.state() == "later")
        #expect(scene.shown().first?["due_at"]?.stringValue == SharedISO8601.plain.string(from: scene.now.addingTimeInterval(day * 60)))
        await scene.look(after: day - 1)
        #expect(scene.starts.isEmpty && scene.waits() == nil)

        await scene.look(after: 1)
        let start = try #require(scene.starts.first)
        #expect(start.workspace == scene.workspace && start.releases == [api])
        #expect(start.name == "later checks api v0.6.0")
        #expect(start.prompt.contains("/crow-release later acme/api@v0.6.0"))
        #expect(start.prompt.contains("acme/api@v0.6.0: case-1#1: No new errors"))
        #expect(!start.prompt.contains(" late)"))
        #expect(scene.state() == "running")
        #expect(scene.shown().first?["session"]?.stringValue == start.session.uuidString)

        await scene.pass(minutes: 120)
        #expect(scene.starts.count == 1)
        try scene.later("passed", ["note": "0 errors in a day"])
        #expect(scene.state() == "passed" && scene.record().later?.first?.openRun == nil)
        #expect(scene.shown().first?["note"] == "0 errors in a day")
        await scene.pass(minutes: 120)
        #expect(scene.starts.count == 1)
    }

    @Test func aDayWithNothingDueStartsNothing() async throws {
        let scene = Scene()
        try await scene.live(checks: [(check, 7)])
        for _ in 0..<6 { await scene.look(after: day) }
        #expect(scene.starts.isEmpty && scene.record().later?.first?.runs == nil)
        await scene.look(after: day)
        #expect(scene.starts.count == 1)
    }

    @Test func nothingIsDueBeforeTheReleaseIsLive() async throws {
        let scene = Scene()
        try await scene.live()
        try scene.change { $0.live = nil; $0.watch = ReleaseWatch(at: scene.now, state: .planned, detail: "") }
        await scene.look(after: 3 * day)
        #expect(scene.starts.isEmpty && scene.state() == "waits")
        #expect(scene.shown().first?["due_at"] == .null)
    }

    @Test func twoReleasesDueTogetherShareOneSession() async throws {
        let scene = Scene()
        try await scene.live()
        try await scene.live("acme/web@v2.0.0", checks: [("a", 1), ("b", 1), ("c", 2)])
        await scene.look(after: day)
        let start = try #require(scene.starts.first)
        #expect(scene.starts.count == 1 && Set(start.releases) == [api, "acme/web@v2.0.0"])
        #expect(start.releases.allSatisfy { start.prompt.contains($0) } && start.parent == nil)
        #expect(start.name.hasSuffix("and 1 more"))
        #expect(scene.state("a", in: "acme/web@v2.0.0") == "running" && scene.state("c", in: "acme/web@v2.0.0") == "later")
        await scene.pass(minutes: 30)
        #expect(scene.starts.count == 1)
    }

    /// A session has one workspace's gateway and tools.
    @Test func releasesOfTwoWorkspacesGetASessionEach() async throws {
        let scene = Scene()
        try await scene.live()
        try await scene.live("acme/web@v2.0.0")
        let other = UUID()
        scene.workspaces = ["acme/web@v2.0.0": other]
        await scene.look(after: day)
        #expect(Dictionary(uniqueKeysWithValues: scene.starts.map { ($0.workspace, $0.releases) })
            == [scene.workspace: [api], other: ["acme/web@v2.0.0"]])
    }

    /// The next day's check waits for the session that has today's, and doesn't
    /// get one of its own beside it.
    @Test func aReleaseHasOneSessionAtATime() async throws {
        let scene = Scene()
        try await scene.live(checks: [("a", 1), ("b", 2)])
        await scene.look(after: day)
        await scene.look(after: day)
        #expect(scene.starts.count == 1 && scene.state("b") == "due")
        try scene.later("passed", name: "a")
        await scene.look(after: 1)
        #expect(scene.starts.count == 2 && scene.state("b") == "running")
    }

    @Test func withTheTrialOffNothingStarts() async throws {
        let scene = Scene()
        try await scene.live()
        scene.on = false
        await scene.look(after: 2 * day)
        #expect(scene.starts.isEmpty && scene.waits() == nil)
        scene.on = true
        await scene.look()
        #expect(scene.starts.count == 1)
    }

    @Test func aReleaseThatWasClosedByHandStartsNothing() async throws {
        let scene = Scene()
        try await scene.live()
        _ = try await scene.service.close(["release": .string(api), "reason": "Not needed"])
        await scene.look(after: 2 * day)
        #expect(scene.starts.isEmpty && scene.state() == "held")
    }

    @Test func aReleaseBeingRolledBackStartsNothing() async throws {
        let scene = Scene()
        try await scene.live()
        try scene.change { record in
            var action = ReleaseAction(id: "a1", kind: ReleaseAction.rollback, approval: nil, startedAt: scene.now)
            action.outcome = "done"
            action.finishedAt = scene.now
            record.actions = [action]
        }
        await scene.look(after: 2 * day)
        #expect(scene.starts.isEmpty && scene.state() == "waits")
    }
}

@Suite("ReleaseSchedule: a restart and a missed time (crow#2021)")
struct ReleaseScheduleRestartTests {
    @Test func aRestartKeepsTheClock() async throws {
        let scene = Scene()
        try await scene.live()
        await scene.look(after: day / 2)
        scene.restart()
        await scene.look(after: day / 2 - 1)
        #expect(scene.starts.isEmpty)
        scene.restart()
        await scene.look(after: 1)
        #expect(scene.starts.count == 1 && scene.shown().first?["late"] == .null)
    }

    @Test func aMissedTimeRunsAtTheNextChanceAndSaysItWasLate() async throws {
        let scene = Scene()
        try await scene.live()
        // Off, or asleep, for the whole time it was due.
        scene.now = scene.now.addingTimeInterval((day + 5 * 60) * 60)
        scene.restart()
        await scene.look()
        #expect(scene.starts.count == 1)
        #expect(scene.starts[0].prompt.contains("case-1#1 (5 hours late)"))
        #expect(scene.shown().first?["late"] == "5 hours")
        try scene.later("passed")
        #expect(scene.shown().first?["late"] == "5 hours")
    }

    @Test func aRestartWhileASessionHasItStartsNoSecondOne() async throws {
        let scene = Scene()
        try await scene.live()
        await scene.look(after: day)
        scene.restart()
        // Crow doesn't know its sessions yet.
        scene.set(.unknown)
        await scene.pass(minutes: 5)
        #expect(scene.starts.count == 1 && scene.state() == "running")
        scene.set(.busy)
        await scene.pass(minutes: 90)
        #expect(scene.starts.count == 1)
    }

    @Test func aSessionThatNeverGetsPastStartingIsATryLikeAnyOther() async throws {
        let scene = Scene()
        try await scene.live()
        await scene.look(after: day)
        for tries in 1...3 {
            #expect(scene.starts.count == tries)
            scene.set(.unknown)
            await scene.pass(minutes: 121)
        }
        #expect(scene.starts.count == 3 && scene.state() == "stuck")
    }

    /// It was written down, and Crow stopped before it opened.
    @Test func aSessionThatNeverOpenedIsStartedAgainAtOnce() async throws {
        let scene = Scene()
        try await scene.live()
        try scene.change { record in
            record.later?[0].runs = [ReleaseLaterRun(session: UUID().uuidString, startedAt: scene.now.addingTimeInterval(day * 60))]
        }
        scene.restart()
        await scene.look(after: day)
        #expect(scene.starts.count == 1)
        #expect(scene.record().later?.first?.runs?.map(\.session) == scene.starts.map(\.session.uuidString))
    }

    /// The write came first: whoever looks while it opens sees that it is taken.
    @Test func aLookWhileASessionOpensStartsNoSecondOne() async throws {
        let scene = Scene()
        try await scene.live()
        scene.duringStart = { [unowned scene] in
            #expect(scene.state() == "running")
            await scene.schedule.tick()
        }
        await scene.look(after: day)
        #expect(scene.starts.count == 1)
    }

    @Test func aDamagedRecordStopsNoOther() async throws {
        let scene = Scene()
        try await scene.live()
        try await scene.live("acme/web@v2.0.0")
        let file = try #require(FileManager.default.enumerator(at: scene.folder, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.first { $0.lastPathComponent.contains("v2.0.0") })
        try Data("{".utf8).write(to: file)
        await scene.look(after: day)
        #expect(scene.starts.map(\.releases) == [[api]])
    }

    @Test func theClockItselfLooks() async throws {
        let scene = Scene()
        try await scene.live()
        scene.now = scene.now.addingTimeInterval(day * 60)
        await scene.schedule.start(after: 0)
        for _ in 0..<1_000 where scene.starts.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        await scene.schedule.stop()
        #expect(scene.starts.count == 1)
    }
}

@Suite("ReleaseSchedule: what an approval covers, and what a person does (crow#2021)")
struct ReleaseScheduleApprovalTests {
    @Test func aCheckNoApprovalCoversWaitsAndTheCardAsks() async throws {
        let scene = Scene()
        try await scene.live(approved: false)
        await scene.look(after: day)
        #expect(scene.starts.isEmpty && scene.state() == "approval")
        #expect(scene.waits()?.isEmpty == false)
        try await scene.approve("reads")
        await scene.look(after: 1)
        #expect(scene.starts.count == 1)
    }

    /// What was approved is the test's words. Other words are another test.
    @Test func aTestThatChangedSinceIsntCovered() async throws {
        let scene = Scene()
        try await scene.live()
        try scene.note("test", errors, "open", ["effects": .array(["writes"]), "does": "Empties the log"])
        await scene.look(after: day)
        #expect(scene.starts.isEmpty && scene.state() == "approval")
    }

    @Test func aTestThatHasItsResultIsStillCoveredWhenItOnlyReads() async throws {
        let scene = Scene()
        try await scene.live()
        try scene.note("test", errors, "passed")
        await scene.look(after: day)
        #expect(scene.starts.count == 1)
    }

    /// Its approval was used up, and the card offers no other.
    @Test func aCheckWhoseApprovalIsUsedUpAsksThePerson() async throws {
        let scene = Scene()
        try await scene.live(approved: false)
        try scene.note("test", errors, "open", ["effects": .array(["writes"]), "does": "Adds a line to the log"])
        try await scene.approve("tests")
        try scene.note("test", errors, "passed")
        await scene.look(after: day)
        #expect(scene.starts.isEmpty)
        #expect(scene.waits() == "No approval covers a later check any more. Say how it went, or skip it: No new errors")
        try await scene.answer("skipped", note: "Not worth it")
        #expect(scene.state() == "skipped" && scene.waits() == nil)
    }

    @Test func aCheckForAPersonShowsOnceWhenItIsDue() async throws {
        let scene = Scene()
        try await scene.live()
        try scene.later("open", ["by": "person"])
        await scene.look(after: day - 1)
        #expect(scene.waits() == nil && scene.row == nil)

        await scene.look(after: 1)
        #expect(scene.starts.isEmpty && scene.state() == "person")
        #expect(scene.waits() == "Check this yourself: No new errors")
        // The release has no session, and still shows.
        #expect(scene.row?["later_waits"] == true && scene.row?["holds_lane"] == false)
        let first = scene.row?["waits_on_you"]
        await scene.look(after: 5 * day)
        scene.restart()
        // The Inbox goes by the words and the time: they stay, so it is one item.
        #expect(scene.row?["waits_on_you"] == first)

        try await scene.answer("passed")
        #expect(scene.waits() == nil && scene.state() == "passed" && scene.shown().first?["by"]?.stringValue != nil)
        #expect(scene.row == nil && scene.starts.isEmpty)
    }

    @Test func theAnswerReachesTheSessionThatKeepsThePage() async throws {
        let scene = Scene()
        try await scene.live()
        try scene.later("open", ["by": "person"])
        await scene.look(after: day)
        try scene.change { $0.messages = nil }
        try await scene.answer("failed", note: "Two carts were empty")
        let message = try #require(scene.record().messages?.last)
        #expect(message.must == true && message.text.contains("Two carts were empty") && message.text.contains("/crow-release later \(api)"))
        #expect(scene.service.pendingMessages().last?.holdsLane == true)
        // They know it failed: they said so.
        #expect(scene.waits() == nil && scene.headline()?.contains("1 later check failed") == true)
        // The session can't change it, and the operator can't say it twice.
        #expect(await refusal { try scene.later("passed") }.contains("so that stays"))
        #expect(try await scene.answer("passed") == "It has a result already")
        try scene.later("open")
        #expect(scene.state() == "person")
    }

    @Test func withTheTrialOffTheCardAnswersNothing() async throws {
        let scene = Scene()
        try await scene.live()
        scene.on = false
        _ = await refusal { try await scene.answer("passed") }
        #expect(scene.record().later?.first?.result == nil)
    }
}

@Suite("ReleaseSchedule: AWS, and sessions that say nothing (crow#2021)")
struct ReleaseScheduleSessionTests {
    @Test func aCheckThatNeedsAWSWaitsForTheSignIn() async throws {
        let scene = Scene()
        try await scene.live()
        await scene.look(after: day)
        scene.set(.aws)
        // Over a weekend. It is neither failed nor given to another session.
        await scene.pass(minutes: 60)
        await scene.look(after: 2 * day)
        #expect(scene.state() == "aws" && scene.starts.count == 1 && scene.waits() == nil)
        #expect(scene.record().later?.first?.triesDone == 0)
        scene.restart()
        await scene.look(after: 1)
        #expect(scene.state() == "aws")

        scene.set(.busy)
        await scene.look(after: 1)
        #expect(scene.state() == "running" && scene.starts.count == 1)
        try scene.later("passed")
        #expect(scene.state() == "passed")
    }

    @Test func anotherSessionTriesWhenOneSaysNothing() async throws {
        let scene = Scene()
        try await scene.live()
        await scene.look(after: day)
        scene.set(.idle)
        await scene.pass(minutes: 59)
        #expect(scene.state() == "running")
        await scene.pass(minutes: 2)
        #expect(scene.state() == "due" && scene.starts.count == 1)
        await scene.pass(minutes: 60)
        #expect(scene.starts.count == 2 && scene.state() == "running")
    }

    @Test func aSessionThatWorksAgainIsntIdle() async throws {
        let scene = Scene()
        try await scene.live()
        await scene.look(after: day)
        scene.set(.idle)
        await scene.pass(minutes: 50)
        scene.set(.busy)
        await scene.pass(minutes: 1)
        scene.set(.idle)
        await scene.pass(minutes: 50)
        #expect(scene.state() == "running" && scene.starts.count == 1)
    }

    /// Nobody could work while the Mac slept.
    @Test func sleepIsntIdleTime() async throws {
        let scene = Scene()
        try await scene.live()
        await scene.look(after: day)
        scene.set(.idle)
        await scene.look(after: 1)
        await scene.look(after: 8 * 60)
        #expect(scene.state() == "running")
    }

    @Test func afterThreeSessionsTheOperatorIsAsked() async throws {
        let scene = Scene()
        try await scene.live()
        await scene.look(after: day)
        for tries in 1...3 {
            #expect(scene.starts.count == tries)
            scene.set(.gone)
            await scene.pass(minutes: 62)
        }
        await scene.look(after: 3 * day)
        #expect(scene.starts.count == 3 && scene.state() == "stuck")
        #expect(scene.waits() == "Crow started 3 sessions for a later check, and none said how it went: No new errors")
        // Not failed: nobody found that.
        #expect(scene.record().later?.first?.result == nil)

        try await scene.answer("again")
        await scene.look(after: 1)
        #expect(scene.starts.count == 4 && scene.waits() == nil)
        #expect(try await scene.answer("again") == "Crow isn't stuck on it any more")
    }

    @Test func aSessionThatCantStartIsTriedAgain() async throws {
        let scene = Scene()
        try await scene.live()
        scene.problem = "No agent is installed"
        await scene.look(after: day)
        #expect(scene.starts.isEmpty && scene.tries == 1 && scene.state() == "due")
        #expect(scene.shown().first?["problem"] == "No agent is installed" && scene.waits() == nil)
        await scene.pass(minutes: 9)
        #expect(scene.tries == 1)
        scene.problem = nil
        await scene.pass(minutes: 1)
        #expect(scene.starts.count == 1 && scene.state() == "running" && scene.waits() == nil)
        #expect(scene.shown().first?["problem"] == .null)
    }

    /// A start that always fails ends as well, also over restarts, and the
    /// operator hears why.
    @Test func afterThreeFailedStartsTheOperatorIsAsked() async throws {
        let scene = Scene()
        try await scene.live()
        scene.problem = "No agent is installed"
        await scene.look(after: day)
        for tries in 1...3 {
            #expect(scene.tries == tries)
            scene.restart()
            await scene.pass(minutes: 10)
        }
        await scene.pass(minutes: 24 * 60)
        #expect(scene.tries == 3 && scene.starts.isEmpty && scene.state() == "stuck")
        #expect(scene.waits() == "Crow can't start a session for a later check: No new errors. No agent is installed")

        scene.problem = nil
        #expect(try await scene.answer("again") == nil)
        await scene.look(after: 1)
        #expect(scene.starts.count == 1 && scene.state() == "running" && scene.waits() == nil)
    }

    @Test func aReleaseWithoutAWorkspaceAsksAfterThreeTriesToo() async throws {
        let scene = Scene()
        try await scene.live()
        scene.noWorkspace = "No workspace has acme/api"
        await scene.look(after: day)
        #expect(scene.state() == "due" && scene.record().later?.first?.triesDone == 1)
        await scene.pass(minutes: 24 * 60)
        #expect(scene.tries == 0 && scene.state() == "stuck" && scene.record().later?.first?.runs?.count == 3)
        #expect(scene.waits() == "Crow can't start a session for a later check: No new errors. No workspace has acme/api")
    }

    /// They then share the next session.
    @Test func aCheckThatFallsDueAfterAFailedStartWaitsWithTheOthers() async throws {
        let scene = Scene()
        try await scene.live(checks: [("a", 1), ("b", 2)])
        scene.problem = "No agent is installed"
        await scene.look(after: 2 * day - 5)
        #expect(scene.tries == 1)
        scene.problem = nil
        await scene.pass(minutes: 9)
        #expect(scene.starts.isEmpty)
        await scene.pass(minutes: 1)
        #expect(scene.starts.count == 1 && scene.state("a") == "running" && scene.state("b") == "running")
    }

    @Test func aLongListStaysWithinWhatAPromptMayHold() throws {
        #expect(ReleaseSchedule.list(["a", "b"]) == "- a\n- b")
        let list = ReleaseSchedule.list((0..<200).map { "\($0) " + String(repeating: "é", count: 1_000) })
        #expect(list.utf8.count < ManagerCreation.maxPromptBytes - 10_000)
        let shown = list.split(separator: "\n").count - 1
        #expect(shown > 10 && list.hasSuffix("\n- and \(200 - shown) more, which the card lists"))
    }
}

@Suite("ReleaseSchedule: results, and the end of a release (crow#2021)")
struct ReleaseScheduleResultTests {
    @Test func aFailedCheckTellsTheOperatorWithTheEvidenceAndFilesNothing() async throws {
        let scene = Scene()
        try await scene.live()
        await scene.look(after: day)
        #expect(await refusal { try scene.later("failed") }.contains("--note"))
        try scene.later("failed", ["note": "412 errors since the deploy, 3 the day before"])
        #expect(scene.waits() == "A later check failed: No new errors. 412 errors since the deploy, 3 the day before")
        #expect(scene.headline()?.contains("1 later check failed") == true)
        #expect(scene.row?["later_waits"] == true)

        // An issue about it waits for its own approval.
        try scene.note("finding", "The log fills up", "open", ["note": "412 errors"])
        #expect(scene.record().findings?.first?.filedAt == nil)
        #expect(!scene.record().approvals.contains { $0.kind == "filing" })

        try await scene.answer("seen")
        #expect(scene.waits()?.contains("A later check failed") != true)
        // The same failure said again isn't news.
        try scene.later("failed", ["note": "Still"])
        #expect(scene.waits()?.contains("A later check failed") != true)
        // Failed is no end.
        await scene.pass(minutes: 60)
        #expect(scene.record().closed == nil && scene.starts.count == 1)
    }

    @Test func aReleaseClosesWhenEveryCheckHasAResult() async throws {
        let scene = Scene()
        try await scene.live(checks: [("a", 1), ("b", 1)])
        try scene.note("test", errors, "passed")
        await scene.look(after: day)
        try scene.later("passed", name: "a")
        await scene.pass(minutes: 15)
        #expect(scene.record().closed == nil)
        try scene.later("skipped", ["note": "The page is gone"], name: "b")
        await scene.pass(minutes: 9)
        #expect(scene.record().closed == nil)
        await scene.pass(minutes: 2)
        let closed = try #require(scene.record().closed)
        #expect(closed.tested == true && closed.by == "Crow")
        #expect(scene.headline()?.hasSuffix("tested. Closed") == true)
        #expect(scene.card()["finished"] == true && scene.waits() == nil)
        #expect(scene.record().approvals.allSatisfy { $0.ended != nil || $0.kind != "reads" })
    }

    @Test func aReleaseWithNothingToCheckIsntClosed() async throws {
        let scene = Scene()
        try await scene.live(checks: [], approved: false)
        try scene.note("test", errors, nil, ["remove": true])
        await scene.look(after: 3 * day)
        #expect(scene.record().closed == nil)
    }

    @Test func aReleaseWithAnOpenOrAFailedTestStaysOpen() async throws {
        let scene = Scene()
        try await scene.live()
        await scene.look(after: day)
        try scene.later("passed")
        await scene.look(after: day)
        #expect(scene.record().closed == nil)
        try scene.note("test", errors, "failed")
        await scene.look(after: day)
        #expect(scene.record().closed == nil)
    }

    @Test func aFailureAfterwardsOpensItAgain() async throws {
        let scene = Scene()
        try await scene.live()
        try scene.note("test", errors, "passed")
        await scene.look(after: day)
        try scene.later("passed")
        await scene.look(after: day)
        #expect(scene.record().closed != nil)
        try scene.later("failed", ["note": "It broke since"])
        #expect(scene.record().closed == nil && scene.waits()?.contains("It broke since") == true)
    }

    /// Days later, the next version isn't out yet and this one turns out bad.
    @Test func aReleaseCrowClosedCanStillBeRolledBack() async throws {
        let scene = Scene()
        try await scene.live()
        try scene.note("test", errors, "passed")
        await scene.look(after: day)
        try scene.later("passed")
        await scene.look(after: day)
        #expect(scene.record().closed?.tested == true)
        _ = try await scene.service.rollback(["release": .string(api), "commands": .array(["./scripts/roll-back"])])
        let offers = scene.card()["approvals"]?.objectValue?.list("offers").compactMap { $0["kind"]?.stringValue } ?? []
        #expect(offers.contains("rollback"))
        await scene.look(after: day)
        #expect(scene.record().closed == nil)
    }

    @Test func aFindingCanStillBeFiledAfterwards() async throws {
        let scene = Scene()
        try await scene.live()
        try scene.note("test", errors, "passed")
        try scene.note("finding", "A typo in the log", "open", ["note": "It says eror"])
        await scene.look(after: day)
        try scene.later("passed")
        await scene.look(after: day)
        #expect(scene.record().closed != nil)
        #expect(scene.waits() != nil && scene.card()["finished"] == false)
    }
}

@Suite("ReleaseSchedule: a newer release (crow#2021)")
struct ReleaseScheduleReplacedTests {
    /// v0.6.1, planned after `scene`'s release.
    private func plan(_ scene: Scene, live: Bool = false) throws {
        try scene.store.transaction { store in
            let id = try ReleaseID("acme/api@v0.6.1")
            var record = try store.record(id) ?? ReleaseRecord(
                id: id, commit: ReleaseWatchFixture.other, createdAt: scene.now, since: "v0.6.0",
                sinceCommit: ReleaseWatchFixture.planned, changes: [])
            if live { Scene.goLive(&record, scene.now) }
            try store.save(record)
            try ReleaseHandOn.run(id, in: store, now: scene.now)
        }
    }
    private let next = "acme/api@v0.6.1"

    @Test func itsLaterChecksMoveWithTheirOpenTest() async throws {
        let scene = Scene()
        try await scene.live()
        await scene.look(after: day)
        let session = scene.starts[0].session
        scene.now = scene.now.addingTimeInterval(60)
        try plan(scene, live: true)

        #expect(scene.record().replaced != nil && scene.state() == "moved")
        #expect(scene.record().later?.first?.runs?.first?.endedAt != nil)
        #expect(scene.record(next).later?.map(\.from) == [api])
        #expect(await refusal { try scene.later("passed") }.contains("moved to \(next)"))
        #expect(try await scene.answer("passed")?.contains(next) == true)
        // Its time counts from the new release, and it needs that one's approval.
        #expect(scene.state(in: next) == "later")
        await scene.look(after: day)
        #expect(scene.starts.map(\.session) == [session] && scene.state(in: next) == "approval")
        try await scene.approve("reads", in: next)
        await scene.look(after: 1)
        #expect(scene.starts.count == 2 && scene.starts[1].releases == [next])

        // Doing it again moves nothing twice.
        try plan(scene)
        #expect(scene.record(next).later?.count == 1)
    }

    @Test func aCheckWhoseTestIsDoneIsNoLongerNeeded() async throws {
        let scene = Scene()
        try await scene.live()
        try scene.note("test", errors, "passed")
        scene.now = scene.now.addingTimeInterval(60)
        try plan(scene, live: true)
        #expect(scene.state() == "not_needed")
        #expect(scene.shown().first?["note"]?.stringValue?.contains("v0.6.1") == true)
        #expect(scene.record(next).later == nil)
        await scene.look(after: 2 * day)
        #expect(scene.starts.isEmpty && scene.waits() == nil)
    }

    @Test func theNextReleaseTakesTheChecksOfAClosedOne() async throws {
        let scene = Scene()
        try await scene.live()
        _ = try await scene.service.close(["release": .string(api), "reason": "The next one is due today"])
        #expect(scene.state() == "held")
        scene.now = scene.now.addingTimeInterval(60)
        try plan(scene)
        #expect(scene.state() == "moved" && scene.state(in: next) == "waits")
        // A check whose test the new release doesn't need goes with the test.
        try scene.note("test", errors, nil, ["remove": true], in: next)
        #expect(scene.shown(next).isEmpty)
    }

    /// It has no approval, and nobody looks at the old release any more.
    @Test func aCheckOfAReplacedReleaseStartsNoSession() async throws {
        let scene = Scene()
        try await scene.live()
        try scene.change { $0.replaced = ReleaseReplaced(by: next, at: scene.now) }
        await scene.look(after: 2 * day)
        #expect(scene.starts.isEmpty && scene.state() == "held")
    }
}

@Suite("ReleaseSchedule: what a session may write (crow#2021)")
struct ReleaseScheduleNoteTests {
    @Test(arguments: ["deploy", "deploy+0d", "deploy+100d", "deploy+1h", "deploy+1.5d", "+1d", "deploy+1d,2d", ""])
    func aTimeThatIsntDaysAfterTheDeployIsRefused(when: String) async throws {
        let scene = Scene()
        try await scene.live()
        #expect(await refusal { try scene.later("open", ["when": .string(when)], name: "x") } != "")
        #expect(scene.record().later?.count == 1)
    }

    @Test func aCheckNeedsATestATimeAndAReason() async throws {
        let scene = Scene()
        try await scene.live()
        #expect(await refusal { try scene.note("later", "x", "open", ["when": "deploy+1d"]) }.contains("--test"))
        #expect(await refusal { try scene.later("open", ["when": "deploy+1d", "test": "Nope"], name: "x") }.contains("no test 'Nope'"))
        #expect(await refusal { try scene.later("open", name: "x") }.contains("--when"))
        #expect(await refusal { try scene.later("open", ["when": "deploy+1d", "by": "me"], name: "x") }.contains("person or session"))
        #expect(await refusal { try scene.later("passed", name: "x") }.contains("list it first"))
        #expect(await refusal { try scene.later("maybe") }.contains("not_needed"))
        #expect(await refusal { try scene.later(nil) }.contains("not_needed"))
        for result in ["skipped", "not_needed"] { #expect(await refusal { try scene.later(result) }.contains("--note")) }
        #expect(await refusal { try scene.note("later", "x", nil, ["remove": true]) }.contains("no later check 'x'"))
        #expect(scene.record().later?.count == 1)
    }

    @Test func aCheckCanBeChangedMovedInTimeAndRemoved() async throws {
        let scene = Scene()
        try await scene.live()
        try scene.later("open", ["when": "deploy+3d"])
        #expect(scene.record().later?.first?.days == 3 && scene.record().later?.first?.what == "No new errors")
        await scene.look(after: day)
        #expect(scene.starts.isEmpty)
        try scene.note("later", check, nil, ["remove": true])
        #expect(scene.shown().isEmpty)
        await scene.look(after: 3 * day)
        #expect(scene.starts.isEmpty)
    }

    /// An older Crow would lose them, so it must refuse the file.
    @Test func aRecordWithLaterChecksNeedsThisCrow() async throws {
        let scene = Scene()
        try await scene.live()
        #expect(scene.record().neededSchema == 4)
        let before = scene.record()
        scene.restart()
        #expect(scene.record() == before && before.later?.count == 1)
    }
}

@Suite("ReleaseSchedule: the daily jobs of the older skill (crow#2021)")
struct ReleaseScheduleOldJobTests {
    private func job(_ name: String = "api-v0.6.0 ops re-checks", _ prompts: [String] = ["/crow-release api-v0.6.0 ops"], target: JobTarget = .newManager)
        -> JobConfig {
        JobConfig(name: name, workspace: "Acme", repo: "", prompts: prompts, schedule: .interval(seconds: 86400), target: target)
    }

    /// A run folder of the skill, with the files given.
    private func write(_ files: [String: String], in scene: Scene, root: String = "release") throws {
        for (name, text) in files {
            let file = scene.folder.appendingPathComponent(".claude/\(root)/api-v0.6.0/\(name)")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
    }

    private func done(_ jobs: [JobConfig], _ scene: Scene) -> [String] {
        ReleaseOldJobs.done(in: jobs, devRoot: scene.folder.path, releases: scene.service).map(\.why)
    }

    @Test func onlyTheSkillsOwnJobsAreLookedAt() {
        #expect(ReleaseOldJobs.folder(job()) == "api-v0.6.0")
        #expect(ReleaseOldJobs.folder(job("api-v0.6.0 ops re-checks", ["/crow-release-test api-v0.6.0 ops"])) == "api-v0.6.0")
        for other in [
            job("My ops re-checks"), job("api-v0.6.0 ops"), job("api-v0.6.0 ops re-checks", ["Read the logs"]),
            job("api-v0.6.0 ops re-checks", ["/crow-release api-v0.6.1 ops"]), job("../x ops re-checks", ["/crow-release ../x ops"]),
            job("api-v0.6.0 ops re-checks", ["/crow-release api-v0.6.0 ops", "And then mail me"]), job(target: .repo),
        ] { #expect(ReleaseOldJobs.folder(other) == nil, "\(other.name) \(other.prompts)") }
    }

    @Test func aJobStaysWhileItsChecksHaveNoOtherClock() async throws {
        let scene = Scene()
        try FileManager.default.createDirectory(at: scene.folder, withIntermediateDirectories: true)
        #expect(done([job()], scene).isEmpty, "no .claude folder: nothing can be told")
        try write(["record.json": #"{"planned": false, "id": "acme/other@v1"}"#, "ops/left.json": #"{"left": [{"key": "case-1#1"}]}"#], in: scene)
        #expect(done([job()], scene).isEmpty)
        try write(["record.json": "{", "ops/left.json": "{"], in: scene)
        #expect(done([job()], scene).isEmpty, "a damaged file says nothing")
    }

    @Test func aJobGoesOnceNothingIsLeftOrCrowKeepsTheClock() async throws {
        let scene = Scene()
        try await scene.live(checks: [])
        try write(["record.json": #"{"id": "\#(api)"}"#], in: scene, root: "release-test")
        #expect(done([job(), job("Nightly", ["Run it"])], scene).isEmpty, "the record has no later check yet")
        try scene.later("open", ["when": "deploy+1d"])
        #expect(done([job(), job("Nightly", ["Run it"])], scene) == ["Crow keeps the clock for \(api)"])
        scene.on = false
        #expect(done([job()], scene).isEmpty, "with the trial off it keeps none")
        try write(["ops/left.json": #"{"left": []}"#], in: scene, root: "release-test")
        #expect(done([job()], scene) == ["no check is left for it"])
        try FileManager.default.removeItem(at: scene.folder.appendingPathComponent(".claude/release-test/api-v0.6.0"))
        #expect(done([job()], scene) == ["its release's folder is gone"])
    }
}
