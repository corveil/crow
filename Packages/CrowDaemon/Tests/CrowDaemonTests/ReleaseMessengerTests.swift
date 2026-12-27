#if os(macOS)
import CrowCore
import CrowEngine
import CrowIPC
import Foundation
import Testing
@testable import CrowDaemon

/// Telling a release's session what the operator did on its card (crow#2018),
/// to a fake runner.
@Suite("ReleaseMessenger (crow#2018)", .serialized)
@MainActor
struct ReleaseMessengerTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("release-messages-\(UUID().uuidString)")
    let runner = AWSSignInServiceTests.FakeRunner()
    let appState = AppState()
    let session = Session(name: "release", agentRuntime: .sdk)

    init() { appState.sessions = [session] }

    var releases: ReleaseRPC {
        ReleaseRPC(
            store: ReleaseStore(directory: folder),
            planner: ReleasePlanner(io: .init(clone: { _ in nil }, git: { _, _ in "" }, gh: { _ in "" })), approving: { true })
    }

    @MainActor final class Clock { var now = Date(timeIntervalSince1970: 1_800_000_000) }
    let clock = Clock()

    func messenger(_ releases: ReleaseRPC? = nil) -> ReleaseMessenger {
        let router = AgentInputRouter(appState: appState, runtime: runner)
        let notices = ChildNoticeController(appState: appState, router: router)
        // It looks again when it is kicked, never by itself here.
        return ReleaseMessenger(
            releases: releases ?? self.releases, router: router, readiness: { notices.readiness(parentID: $0) },
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) }, now: { [clock] in clock.now }, log: { _ in })
    }

    func write(_ texts: [String]) throws {
        try ReleaseStore(directory: folder).transaction { store in
            var record = ReleaseRecord(
                id: try ReleaseID("acme/api@v1.0"), commit: String(repeating: "a", count: 40), createdAt: .now, since: "v0.9",
                sinceCommit: String(repeating: "b", count: 40), changes: [], session: session.id.uuidString)
            record.messages = texts.map { ReleaseMessage(text: $0, at: .now) }
            try store.save(record)
        }
    }

    func pass(_ messenger: ReleaseMessenger) async {
        messenger.kick()
        await messenger.idle()
    }

    @Test func eachMessageGoesOnceInOrderAcrossARestart() async throws {
        try write(["first", "second"])
        var messenger = messenger()
        await pass(messenger)
        await pass(messenger)
        await pass(messenger)
        #expect(runner.sent.map(\.text) == ["first", "second"])
        #expect(runner.sent.allSatisfy { $0.session == session.id && $0.mode == .queue })
        messenger = self.messenger()
        await pass(messenger)
        #expect(runner.sent.count == 2 && releases.pendingMessages().isEmpty)
    }

    @Test func aBusySessionIsToldOnceItsTurnEnds() async throws {
        try write(["approved"])
        runner.turn = "running"
        let messenger = messenger()
        await pass(messenger)
        #expect(runner.sent.isEmpty && releases.pendingMessages().count == 1)
        runner.turn = "idle"
        await pass(messenger)
        #expect(runner.sent.map(\.text) == ["approved"])
    }

    @Test func aRefusedMessageIsTriedAgainUnderAnotherID() async throws {
        try write(["approved"])
        let id = try #require(releases.pendingMessages().first?.message.id)
        runner.failNext(.runnerFailed("no"))
        let messenger = messenger()
        await pass(messenger)
        #expect(runner.sent.isEmpty)
        clock.now += ReleaseMessenger.retry
        await pass(messenger)
        #expect(runner.sent.count == 1 && runner.sent[0].commandID != id)
    }

    /// As `crowd` wires it: every write of a record starts a pass, and a
    /// refusal writes one.
    @Test func aRefusedMessageWaitsOutItsDelayWhateverElseIsWritten() async throws {
        let box = ReleaseMessengerBox()
        let store = ReleaseStore(directory: folder, changed: { Task { @MainActor in box.messenger?.kick() } })
        let messenger = messenger(ReleaseRPC(
            store: store, planner: ReleasePlanner(io: .init(clone: { _ in nil }, git: { _, _ in "" }, gh: { _ in "" })),
            approving: { true }))
        box.messenger = messenger
        try write(["approved"])
        runner.refusing = true
        defer { runner.refusing = false } // Or a loop would never end.
        // Not `idle()`: with a loop it never comes.
        func settle() async throws {
            for _ in 0..<10 {
                messenger.kick()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await settle()
        #expect(runner.attempts.count == 1)
        clock.now += ReleaseMessenger.retry
        try await settle()
        #expect(runner.attempts.count == 2, "the second wait is longer")
        clock.now += ReleaseMessenger.retry
        try await settle()
        #expect(runner.attempts.count == 2)
        runner.refusing = false
        clock.now += ReleaseMessenger.retry
        try await settle()
        #expect(runner.sent.map(\.text) == ["approved"] && Set(runner.attempts).count == 3)
    }

    @Test func aSessionThatIsGoneIsNotWaitedFor() async throws {
        try write(["approved"])
        appState.sessions = []
        await pass(messenger())
        #expect(runner.sent.isEmpty && releases.pendingMessages().isEmpty)
    }

    /// Its card shows in the primary Manager then (crow#2019), so that is told.
    @Test(arguments: ["deleted", "archived", "none", "nobody waits"])
    func theManagerStandsInWhileOthersWaitForTheRelease(_ session: String) async throws {
        try write(["roll it back"])
        try ReleaseStore(directory: folder).transaction { store in
            var record = try #require(try store.record(ReleaseID("acme/api@v1.0")))
            if session == "none" { record.session = nil }
            record.watch = ReleaseWatch(at: .now, state: session == "nobody waits" ? .live : .deployFailed, detail: "")
            record.watch?.tag = .init(commit: record.commit, seenAt: .now)
            try store.save(record)
        }
        let manager = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager, agentRuntime: .sdk)
        var archived = self.session
        archived.status = .archived
        appState.sessions = session == "archived" ? [manager, archived] : [manager]
        await pass(messenger())
        #expect(runner.sent.map(\.session) == (session == "nobody waits" ? [] : [AppState.managerSessionID]))
        #expect(releases.pendingMessages().isEmpty)
    }
}
#endif
