import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// The CI chip's facts (crow#2007), behind the `ci.fullChip` trial flag: which
/// sessions get them, and from what. No GitHub: the queue's IO is a stub.
@Suite("CI chip facts (crow#2007)")
@MainActor
struct CIFullChipTests {
    let appState = AppState()

    /// A session per PR of `o/r`, each on branch b<n>.
    func add(_ n: Int, repo: String = "o/r", _ status: PRStatus) -> UUID {
        let s = Session(name: "r-\(n)", status: .active, kind: .work)
        appState.sessions.append(s)
        appState.links[s.id] = [SessionLink(
            sessionID: s.id, label: "PR #\(n)", url: "https://github.com/\(repo)/pull/\(n)", linkType: .pr)]
        appState.prStatus[s.id] = status
        return s.id
    }

    func config(flag: Bool = true, queue: Bool = false) -> AppConfig {
        var config = AppConfig()
        config.experiments[ExperimentSpec.ciFullChip.key] = ExperimentState(enabled: flag)
        config.ciQueue.enabled = queue
        return config
    }

    /// The row's `ci_full`, or nil for none.
    func ci(_ id: UUID, _ config: AppConfig?, queue: CIQueueController? = nil) -> JSONValue? {
        CIFullChipSource(appState: appState, config: config, queue: queue)?.snapshot(for: id)?.json
    }

    func queue(_ prs: [CIQueuePR]) -> CIQueueController {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ci-full-\(UUID().uuidString)")
        let byNumber = Dictionary(uniqueKeysWithValues: prs.map { ($0.number, $0) })
        return CIQueueController(
            appState: appState, store: CIQueueControlsStore(directory: dir),
            io: .init(
                readPR: { _, n in byNumber[n].map { .success($0) } ?? .failure(CIQueueIOError("offline")) },
                labeledOpen: { _ in [] }, behindBy: { _, _, _ in 0 },
                addLabel: { _, _, _ in nil }, removeLabel: { _, _, _ in nil }, updateBranch: { _, _ in nil }),
            enabledProvider: { true })
    }

    let waiting = PRStatus(checksPass: .unknown, usesCIGate: true, awaitsFullSuite: true)

    @Test func theFlagShipsRegisteredAndOff() {
        #expect(ExperimentRegistry.spec("ci.fullChip") == .ciFullChip)
        #expect(ExperimentSpec.ciFullChip.scope == .global)
        #expect(!ExperimentFlags.isOn(.ciFullChip, in: AppConfig()))
    }

    @Test func withTheFlagOffThereIsNothing() {
        let id = add(1, waiting)
        for off in [nil, AppConfig(), config(flag: false)] as [AppConfig?] {
            #expect(ci(id, off) == nil)
        }
    }

    @Test func theLabelShowsWithTheQueueOff() {
        let id = add(1, PRStatus(checksPass: .passing, usesCIGate: true, fullSuite: .passed))
        #expect(ci(id, config()) == .object([
            "label": .bool(true), "suite": .string("passed"), "awaits_label": .bool(false), "queue": .null]))
        let unlabeled = add(2, waiting)
        #expect(ci(unlabeled, config()) == .object([
            "label": .bool(false), "suite": .null, "awaits_label": .bool(true), "queue": .null]))
    }

    @Test func onlyAnOpenPRInAConventionRepoGetsOne() {
        let merged = add(1, PRStatus(mergeable: .merged, isOpen: false, usesCIGate: true, fullSuite: .passed))
        let closed = add(2, PRStatus(isOpen: false, usesCIGate: true))
        let other = add(3, repo: "o/plain", PRStatus(checksPass: .passing))
        // No checks on its head yet, but its repo follows the convention.
        let fresh = add(4, PRStatus())
        #expect(ci(merged, config()) == nil)
        #expect(ci(closed, config()) == nil)
        #expect(ci(other, config()) == nil)
        #expect(ci(fresh, config())?.objectValue?["awaits_label"] == .bool(false))
    }

    @Test func theQueuePlaceShowsOnlyWhileTheQueueIsOnAndThePRUnlabeled() async {
        let id = add(1, waiting)
        let controller = queue([CIQueuePR(number: 1, review: "REVIEW_REQUIRED", labels: ["crow:merge"], hasGate: true)])
        await controller.tick()
        #expect(ci(id, config(queue: true), queue: controller)?.objectValue?["queue"] == .object([
            "phase": .string("waiting"), "reasons": .array([.string("not approved yet")])]))
        // Off in the config wins over what the controller still remembers.
        #expect(ci(id, config(), queue: controller)?.objectValue?["queue"] == .null)
        // The label wins over the queue.
        appState.prStatus[id]?.fullSuite = .running
        #expect(ci(id, config(queue: true), queue: controller)?.objectValue?["queue"] == .null)
    }
}
