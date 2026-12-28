import Foundation
import Testing
import CrowCore
@testable import CrowEngine

/// Where the queue says a PR stands, for the CI chip (crow#2007).
@Suite("CI queue place (crow#2007)")
@MainActor
struct CIQueuePlaceTests {
    typealias C = CIQueueControllerTests

    func place(_ f: C.Fixture, _ n: Int) -> CIQueuePlace? { f.controller.place(repo: "O/r", number: n) }

    @Test func nothingBeforeTheFirstReadOrForAPRItDoesNotHave() async {
        let f = C().fixture([11], prs: [C.holding(11)])
        #expect(place(f, 11) == nil)
        await f.controller.tick()
        #expect(place(f, 99) == nil)
        #expect(f.controller.place(repo: "o/other", number: 11) == nil)
    }

    @Test func theLineBehindAHolder() async {
        let f = C().fixture([11, 12, 13, 14], prs: [C.holding(11), C.pr(14, review: "REVIEW_REQUIRED")])
        await f.controller.tick()
        #expect(place(f, 11)?.phase == .updating, "labeled, until the board reads the label")
        #expect(place(f, 12) == CIQueuePlace(phase: .next, reasons: ["after #11"]))
        #expect(place(f, 13) == CIQueuePlace(phase: .waiting, reasons: ["2 PRs ahead of it in the queue"]))
        #expect(place(f, 14) == CIQueuePlace(phase: .waiting, reasons: ["not approved yet"]))
    }

    @Test func pickedThenLabeledIsUpdatingUntilTheNextRead() async {
        let f = C().fixture([11, 12])
        f.gh.behind["h11"] = 2
        await f.controller.tick()
        #expect(place(f, 11) == CIQueuePlace(phase: .updating, reasons: ["updating it from its base"]))
        #expect(place(f, 12) == CIQueuePlace(phase: .next, reasons: ["after #11"]))

        f.gh.behind["h11"] = 0
        await f.controller.tick()
        #expect(f.gh.writes.last == "add 11")
        // The state the queue holds was read before the label went on.
        #expect(place(f, 11) == CIQueuePlace(phase: .updating, reasons: ["ci:full was just added"]))
        #expect(place(f, 12)?.phase == .next)
        await f.controller.tick()
        #expect(place(f, 11)?.phase == .updating)
    }

    @Test func aHeldPRAndAStoppedQueueSayWhy() async throws {
        let f = C().fixture([11, 12, 13], prs: [C.holding(11)])
        try f.store.update(repo: "o/r") { $0.hold = [12] }
        await f.controller.tick()
        #expect(place(f, 12) == CIQueuePlace(phase: .waiting, reasons: ["held by the operator"]))
        #expect(place(f, 13)?.phase == .next)

        // Told at once, without waiting for the next read.
        try await f.controller.perform(.stop, repo: "o/r", pr: nil)
        #expect(place(f, 13) == CIQueuePlace(phase: .waiting, reasons: ["the queue is stopped for this repo"]))
        try await f.controller.perform(.start, repo: "o/r", pr: nil)
        #expect(place(f, 13)?.phase == .next)
        try await f.controller.perform(.stop, repo: "o/r", pr: nil)
        await f.controller.tick()
        #expect(place(f, 13)?.reasons == ["the queue is stopped for this repo"])
    }

    @Test func aQueueWaitingOnTheOperatorSaysSo() async throws {
        var removed = C.pr(11)
        removed.labeledAt = C.P.date("2026-10-23T10:00:00Z")
        removed.unlabeledAt = C.P.date("2026-10-23T10:30:00Z")
        let f = C().fixture([11, 12], prs: [removed])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        await f.controller.tick()
        for n in [11, 12] {
            #expect(place(f, n)?.phase == .waiting)
            #expect(place(f, n)?.reasons.first?.contains("removed from #11") == true)
        }
    }

    @Test func anUnreadablePRHoldsTheLine() async {
        let f = C().fixture([11, 12])
        f.gh.unreadable = [11]
        await f.controller.tick()
        #expect(place(f, 12) == CIQueuePlace(phase: .waiting, reasons: ["the queue could not read #11"]))
    }

    @Test func aPRWithoutCrowMergeSaysSoAndALetRunPRHasNoPlace() async throws {
        let f = C().fixture([11, 12], prs: [C.pr(11, labels: []), C.pr(12)])
        try f.store.update(repo: "o/r") { $0.run = [12] }
        await f.controller.tick()
        #expect(place(f, 11) == CIQueuePlace(phase: .waiting, reasons: ["no crow:merge"]))
        #expect(place(f, 12) == nil)
    }

    /// crow#1977: a PR on Ask me says so, and one on Hold waits for nothing.
    @Test func thePlaceOfAPRNotSetToShip() async {
        let f = C().fixture([11, 12], prs: [C.pr(11, labels: []), C.pr(12, labels: [])])
        f.appState.sessions[0].mergeSetting = .chosen(.ask)
        f.appState.sessions[1].mergeSetting = .chosen(.hold)
        f.controller.mergeSettingProvider = { $0.mergeSetting?.mode }
        await f.controller.tick()
        #expect(place(f, 11) == CIQueuePlace(phase: .waiting, reasons: ["set to Ask me"]))
        #expect(place(f, 12) == nil)
    }

    @Test func turnedOffTheQueueForgetsEveryPlace() async {
        let f = C().fixture([11, 12], prs: [C.holding(11)])
        await f.controller.tick()
        #expect(place(f, 12) != nil)
        f.notices.enabled = false
        await f.controller.tick()
        #expect(place(f, 12) == nil)
    }
}
