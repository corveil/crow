import Foundation
import Testing
import CrowCore
import CrowIPC
@testable import CrowEngine

/// The CI queue controller (crow#1787) against a fake GitHub: the skill's
/// Phase 5 event table with no agent turn, the operator decisions and their
/// actions, the stale-read guard, and "off means no writes".
@Suite("CI queue controller (crow#1787)")
@MainActor
struct CIQueueControllerTests {
    typealias P = CIQueuePolicyTests

    /// GitHub, in memory. Label writes record timeline events so the
    /// controller's label-event checks see what a real read would.
    final class FakeGitHub: @unchecked Sendable {
        var prs: [Int: CIQueuePR] = [:]
        var behind: [String: Int] = [:]
        var unreadable: Set<Int> = []
        var writes: [String] = []
        var now = P.date("2026-10-23T11:00:00Z")
        /// What update-branch does to a PR: the new head, and a run on it.
        var onUpdate: [Int: (head: String, workflows: [String])] = [:]
        var failUpdate: Set<Int> = []

        func io() -> CIQueueController.IO {
            CIQueueController.IO(
                readPR: { _, n in
                    if self.unreadable.contains(n) { return .failure(CIQueueIOError("502")) }
                    guard let pr = self.prs[n] else { return .failure(CIQueueIOError("not found")) }
                    return .success(pr)
                },
                labeledOpen: { _ in
                    self.prs.values.filter { $0.isOpen && $0.fullLabel }.map { CIQueueForeignPR(number: $0.number) }
                },
                behindBy: { _, _, sha in self.behind[sha] ?? 0 },
                addLabel: { _, n, label in
                    self.writes.append("add \(n)")
                    self.prs[n]?.labels.append(label)
                    self.prs[n]?.labeledAt = self.now
                    self.prs[n]?.run = CIQueueRun(state: .pending)
                    return nil
                },
                removeLabel: { _, n, label in
                    self.writes.append("remove \(n)")
                    self.prs[n]?.labels.removeAll { $0 == label }
                    self.prs[n]?.unlabeledAt = self.now
                    self.prs[n]?.run = nil
                    return nil
                },
                updateBranch: { _, n in
                    self.writes.append("update \(n)")
                    if self.failUpdate.contains(n) { return CIQueueIOError("HTTP 422: merge conflict") }
                    if let u = self.onUpdate[n] {
                        self.prs[n]?.head = u.head
                        self.prs[n]?.headWorkflows = u.workflows
                        self.prs[n]?.headRuns = u.workflows.count
                    }
                    return nil
                },
                now: { self.now })
        }
    }

    struct Fixture {
        let appState: AppState
        let gh: FakeGitHub
        let controller: CIQueueController
        let store: CIQueueControlsStore
        var notices: Box
    }

    /// The buttons of the one open decision, as `get-ci-queue` gives them to
    /// the Merge train page.
    func openButtons(_ f: Fixture) throws -> [[String: JSONValue]] {
        guard case .object(let status) = f.controller.statusJSON(),
              case .array(let decisions)? = status["decisions"] else { return [] }
        #expect(decisions.count == 1)
        guard case .object(let decision)? = decisions.first,
              case .array(let actions)? = decision["actions"] else { return [] }
        return actions.compactMap { if case .object(let o) = $0 { o } else { nil } }
    }

    func labels(_ buttons: [[String: JSONValue]]) -> [String] {
        buttons.compactMap { $0["label"]?.stringValue }
    }

    final class Box { var notices: [CIQueueNotice] = []; var enabled = true }

    /// Sessions for each PR number, each on branch b<n>; PRs default to an
    /// open, approved, crow:merge PR with a CI Gate check and a run on its head.
    func fixture(_ numbers: [Int], prs: [CIQueuePR] = []) -> Fixture {
        let appState = AppState()
        for n in numbers {
            let s = Session(name: "r-\(n)", status: .active, kind: .work)
            appState.sessions.append(s)
            appState.links[s.id] = [SessionLink(
                sessionID: s.id, label: "PR #\(n)", url: "https://github.com/o/r/pull/\(n)", linkType: .pr)]
            appState.worktrees[s.id] = [SessionWorktree(
                sessionID: s.id, repoName: "r", repoPath: "/r", worktreePath: "/r-\(n)", branch: "b\(n)",
                isPrimary: true)]
        }
        let gh = FakeGitHub()
        for n in numbers {
            gh.prs[n] = Self.pr(n)
        }
        for pr in prs { gh.prs[pr.number] = pr }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ciq-\(UUID().uuidString)")
        let store = CIQueueControlsStore(directory: dir)
        let box = Box()
        var timing = CIQueueController.Timing()
        timing.selfWriteGrace = 0
        let controller = CIQueueController(
            appState: appState, store: store, io: gh.io(), timing: timing, enabledProvider: { box.enabled })
        controller.onNotice = { box.notices.append($0) }
        controller.tickAfterActions = false
        controller.respondToFailedChecksProvider = { true }
        controller.autoMergeWatcherEnabledProvider = { true }
        return Fixture(appState: appState, gh: gh, controller: controller, store: store, notices: box)
    }

    static func pr(
        _ n: Int, labels: [String] = ["crow:merge"], created: Int = 0, review: String = "APPROVED",
        run: CIQueueRun? = nil, labeledAt: Date? = nil
    ) -> CIQueuePR {
        CIQueuePR(
            number: n, url: "https://github.com/o/r/pull/\(n)", title: "PR \(n)",
            createdAt: P.date("2026-10-23T08:00:00Z").addingTimeInterval(TimeInterval(created + n)),
            head: "h\(n)", headRef: "b\(n)", review: review, labels: labels,
            labeledAt: labeledAt, hasGate: true, headRuns: 1, headWorkflows: ["Test"], gatedWorkflows: ["Test"],
            run: run)
    }

    static func holding(_ n: Int, _ state: CIQueueRunState = .running, completedAt: Date? = nil) -> CIQueuePR {
        pr(n, labels: ["crow:merge", "ci:full"],
           run: CIQueueRun(state: state, url: "https://run/\(n)", completedAt: completedAt, failedChecks: state == .failure ? ["Lint"] : []),
           labeledAt: P.date("2026-10-23T10:00:00Z"))
    }

    // MARK: Normalize

    @Test func contentionIsStrippedAndTheHolderKept() async throws {
        let f = fixture([11, 12, 16], prs: [Self.holding(11), Self.holding(16)])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        await f.controller.tick()
        #expect(f.gh.writes == ["remove 16"])
        #expect(try f.store.load(repo: "o/r")?.holder == 11)
    }

    @Test func aStaleLabelReadIsNotStripped() async throws {
        var stale = Self.holding(16)
        stale.unlabeledAt = P.date("2026-10-23T10:30:00Z") // after its labeledAt
        let f = fixture([11, 16], prs: [Self.holding(11), stale])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        await f.controller.tick()
        #expect(f.gh.writes.isEmpty)
    }

    @Test func aNotReadyStripSaysHowToLetItRun() async throws {
        var early = Self.holding(16)
        early.review = "REVIEW_REQUIRED"
        early.labeledBy = "dgershman"
        let f = fixture([11, 16], prs: [Self.holding(11), early])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        await f.controller.tick()
        #expect(f.gh.writes == ["remove 16"])
        let notice = try #require(f.notices.notices.first)
        #expect(notice.body.contains("let it run"))

        try await f.controller.perform(.letRun, repo: "o/r", pr: 16)
        #expect(f.gh.writes == ["remove 16", "add 16"])
        #expect(try f.store.load(repo: "o/r")?.run == [16])
        await f.controller.tick()
        #expect(f.gh.writes == ["remove 16", "add 16"], "a let-run PR is never stripped again")
    }

    // MARK: Advance

    @Test func advanceLabelsTheNextReadyPRWhenItIsUpToDate() async throws {
        let f = fixture([12, 16])
        await f.controller.tick()
        #expect(f.gh.writes == ["add 12"])
        #expect(try f.store.load(repo: "o/r")?.holder == 12)
        await f.controller.tick()
        #expect(f.gh.writes == ["add 12"], "the holder runs; nothing else is labeled")
    }

    /// crow#1909: a repo on both lists, an empty
    /// review decision and the red `CI Gate` every unlabeled PR has.
    @Test func aPassingSelfReviewIsReadyWithTheAutonomyFlagOff() async throws {
        let listed = AppConfig(workspaces: [WorkspaceInfo(
            name: "w", mergeWithoutReviewRepos: ["o/r"], selfReviewRepos: ["o/r"])])
        func run(
            _ config: AppConfig, _ change: (inout CIQueuePR) -> Void = { _ in }
        ) async throws -> (writes: [String], reasons: [String]) {
            var pr = Self.pr(12, review: "")
            pr.checksState = "FAILURE"
            pr.reviewsFetched = true
            pr.selfReviewState = .passing
            change(&pr)
            let f = fixture([12], prs: [pr])
            let appState = f.appState
            f.controller.mergeGateRulesProvider = { id, repo in
                .forSession(id, repoSlug: repo, approval: .decision, appState: appState, config: config)
            }
            await f.controller.tick()
            pr.gate = MergeGateRules.forSession(
                appState.sessions[0].id, repoSlug: "o/r", approval: .decision, appState: appState, config: config)
            return (f.gh.writes, pr.reasons)
        }

        let passed = try await run(listed)
        #expect(passed.reasons.isEmpty)
        #expect(passed.writes == ["add 12"])

        for state in [SelfReviewState.missing, .pending, .failing] {
            let held = try await run(listed) { $0.selfReviewState = state }
            #expect(held.writes.isEmpty)
            #expect(held.reasons.count == 1 && held.reasons[0].contains("crow/review"), "\(held.reasons)")
        }

        #expect(try await run(listed) { $0.latestReviewStates = ["CHANGES_REQUESTED"] }.writes.isEmpty)
        #expect(try await run(listed) { $0.review = "CHANGES_REQUESTED" }.writes.isEmpty)
        #expect(try await run(listed) { $0.hasPendingReviewRequest = true }.writes.isEmpty)

        let unlisted = try await run(AppConfig(workspaces: [WorkspaceInfo(name: "w")]))
        #expect(unlisted.writes.isEmpty)
        #expect(unlisted.reasons.count == 1 && unlisted.reasons[0].hasPrefix("review decision is"))
    }

    @Test func advanceUpdatesABehindBranchFirst() async throws {
        let f = fixture([12, 16])
        f.gh.behind["h12"] = 2
        f.gh.onUpdate[12] = ("h12b", [])
        await f.controller.tick()
        #expect(f.gh.writes == ["update 12"])
        // Up to date now, but the new head's own run hasn't started.
        await f.controller.tick()
        #expect(f.gh.writes == ["update 12"])
        f.gh.prs[12]?.headWorkflows = ["Test"]
        await f.controller.tick()
        #expect(f.gh.writes == ["update 12", "add 12"])
    }

    @Test func advanceLabelsAfterTheRunStartTimeoutAnyway() async throws {
        let f = fixture([12])
        f.gh.prs[12]?.headWorkflows = []
        f.gh.prs[12]?.headRuns = 0
        await f.controller.tick()
        #expect(f.gh.writes.isEmpty)
        f.gh.now = f.gh.now.addingTimeInterval(90)
        await f.controller.tick()
        #expect(f.gh.writes == ["add 12"])
    }

    @Test func aFailedUpdateHoldsThePRAndMovesOn() async throws {
        let f = fixture([12, 16])
        f.gh.behind["h12"] = 1
        f.gh.failUpdate = [12]
        await f.controller.tick()
        #expect(f.gh.writes == ["update 12", "add 16"])
        #expect(try f.store.load(repo: "o/r")?.hold == [12])
        #expect(f.notices.notices.contains { $0.pr == 12 && $0.body.contains("Release it") })
    }

    @Test func mergedHolderAdvancesWithNoAgentTurn() async throws {
        let f = fixture([11, 12], prs: [Self.holding(11)])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        await f.controller.tick()
        #expect(f.gh.writes.isEmpty)
        f.gh.prs[11]?.state = "MERGED"
        f.gh.prs[11]?.mergedAt = P.date("2026-10-23T10:12:00Z")
        await f.controller.tick()
        #expect(f.gh.writes == ["add 12"])
        #expect(try f.store.load(repo: "o/r")?.holder == 12)
    }

    @Test func heldPRsAreNeverLabeled() async throws {
        let f = fixture([12, 16])
        try f.store.update(repo: "o/r") { $0.hold = [12] }
        await f.controller.tick()
        #expect(f.gh.writes == ["add 16"])
    }

    // MARK: Holder events

    @Test func failedHolderKeepsItsLabelThenAsks() async throws {
        let done = P.date("2026-10-23T10:20:00Z")
        let f = fixture([11, 12], prs: [Self.holding(11, .failure, completedAt: done)])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        f.gh.now = done.addingTimeInterval(60)
        await f.controller.tick()
        #expect(f.gh.writes.isEmpty, "a failed holder keeps ci:full and the queue holds")
        #expect(f.notices.notices.isEmpty)

        f.gh.now = done.addingTimeInterval(2700)
        await f.controller.tick()
        #expect(f.notices.notices.count == 1)
        let buttons = try openButtons(f)
        #expect(labels(buttons) == ["Keep waiting", "Skip (hold it)"])
        #expect(buttons.first?["cli"] == .string("crow ci-queue ack --repo o/r --pr 11"))

        try await f.controller.perform(.ack, repo: "o/r", pr: 11)
        guard case .object(let status) = f.controller.statusJSON() else { Issue.record(); return }
        #expect(status["decisions"] == .array([]))
        f.gh.now = done.addingTimeInterval(2800)
        await f.controller.tick()
        #expect(f.notices.notices.count == 1, "keep waiting restarts the wait")

        try await f.controller.perform(.hold, repo: "o/r", pr: 11)
        await f.controller.tick()
        #expect(f.gh.writes == ["remove 11", "add 12"], "skip: the held holder is stripped and the next PR runs")
    }

    @Test func respondToFailedChecksOffDispatchesTheFix() async throws {
        let done = P.date("2026-10-23T10:20:00Z")
        let f = fixture([11], prs: [Self.holding(11, .failure, completedAt: done)])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        var dispatched: [UUID] = []
        f.controller.respondToFailedChecksProvider = { false }
        f.controller.dispatchFix = { dispatched.append($0); return true }
        f.gh.now = done.addingTimeInterval(60)
        await f.controller.tick()
        await f.controller.tick()
        #expect(dispatched.count == 1)
    }

    @Test func skippedSuiteIsRelabeledOnce() async throws {
        let done = P.date("2026-10-23T10:00:01Z")
        let f = fixture([11], prs: [Self.holding(11, .skipped, completedAt: done)])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        f.gh.now = done.addingTimeInterval(130)
        await f.controller.tick()
        #expect(f.gh.writes == ["remove 11", "add 11"])
    }

    @Test func greenBehindUpdatesTheBranch() async throws {
        let done = P.date("2026-10-23T10:20:00Z")
        var green = Self.holding(11, .success, completedAt: done)
        green.mergeState = "BEHIND"
        let f = fixture([11, 12], prs: [green])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        f.gh.now = done.addingTimeInterval(900)
        await f.controller.tick()
        await f.controller.tick()
        #expect(f.gh.writes == ["update 11"])
    }

    @Test func aFailedGreenBehindUpdateHoldsAndAsks() async throws {
        let done = P.date("2026-10-23T10:20:00Z")
        var green = Self.holding(11, .success, completedAt: done)
        green.mergeState = "BEHIND"
        let f = fixture([11, 12], prs: [green])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        f.gh.failUpdate = [11]
        f.gh.now = done.addingTimeInterval(900)
        await f.controller.tick()
        #expect(f.gh.writes == ["update 11"])
        #expect(try f.store.load(repo: "o/r")?.hold == [11], "a failed update holds the holder")
        let ask = try #require(f.notices.notices.last)
        #expect(ask.pr == 11)
        #expect(ask.body.contains("Release it"))
        // The once-per-head key would block a retry and BEHIND never turns into
        // stuck-after-green, so without the hold the queue would sit on it.
        await f.controller.tick()
        #expect(f.gh.writes == ["update 11", "remove 11", "add 12"], "the held holder is stripped and the next PR runs")
    }

    @Test func greenNotMergingAsksWithOpenPR() async throws {
        let done = P.date("2026-10-23T10:20:00Z")
        var green = Self.holding(11, .success, completedAt: done)
        green.mergeState = "BLOCKED"
        let f = fixture([11], prs: [green])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        f.gh.now = done.addingTimeInterval(900)
        await f.controller.tick()
        let ask = try #require(f.notices.notices.first)
        #expect(try labels(openButtons(f)) == ["Open PR"])
        #expect(ask.body.contains("crow merge-gate --pr"))
    }

    // MARK: Label removed

    @Test func aRemovedHolderLabelWaitsForTheOperator() async throws {
        var removed = Self.pr(11)
        removed.labeledAt = P.date("2026-10-23T10:00:00Z")
        removed.unlabeledAt = P.date("2026-10-23T10:30:00Z")
        removed.unlabeledBy = "teammate"
        let f = fixture([11, 12], prs: [removed])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        await f.controller.tick()
        #expect(f.gh.writes.isEmpty, "never re-added unasked, and nothing else advances")
        let ask = try #require(f.notices.notices.first)
        #expect(try labels(openButtons(f)) == ["Re-add", "Skip", "Stop queue"])
        #expect(ask.body.contains("@teammate"))
        await f.controller.tick()
        #expect(f.notices.notices.count == 1, "asked once")

        try await f.controller.perform(.relabel, repo: "o/r", pr: 11)
        #expect(f.gh.writes == ["add 11"])
        await f.controller.tick()
        #expect(f.gh.writes == ["add 11"])
    }

    @Test func skippingARemovedHolderAdvances() async throws {
        var removed = Self.pr(11)
        removed.labeledAt = P.date("2026-10-23T10:00:00Z")
        removed.unlabeledAt = P.date("2026-10-23T10:30:00Z")
        let f = fixture([11, 12], prs: [removed])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        await f.controller.tick()
        try await f.controller.perform(.hold, repo: "o/r", pr: 11)
        await f.controller.tick()
        #expect(f.gh.writes == ["add 12"])
    }

    // MARK: Manual-merge PRs

    @Test func aNewSessionPRThatIsntShipIsAskedAboutOnce() async throws {
        let f = fixture([11, 14], prs: [Self.holding(11), Self.pr(14, labels: [])])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        await f.controller.tick()
        #expect(f.notices.notices.isEmpty, "PRs there at the first read count as seen")

        let s = Session(name: "r-15", status: .active, kind: .work)
        f.appState.sessions.append(s)
        f.appState.links[s.id] = [SessionLink(
            sessionID: s.id, label: "PR", url: "https://github.com/o/r/pull/15", linkType: .pr)]
        f.appState.worktrees[s.id] = [SessionWorktree(
            sessionID: s.id, repoName: "r", repoPath: "/r", worktreePath: "/r-15", branch: "b15", isPrimary: true)]
        f.gh.prs[15] = Self.pr(15, labels: [])
        await f.controller.tick()
        await f.controller.tick()
        #expect(f.notices.notices.count == 1)
        let buttons = try openButtons(f)
        #expect(labels(buttons) == ["Ship", "Hold"])
        #expect(buttons.map { $0["method"] } == [.string("set-autonomy"), .string("set-autonomy")])
        #expect(buttons.map { $0["params"] } == ["ship", "hold"].map {
            .object(["session_id": .string(s.id.uuidString), "autonomy": .string($0)])
        })
        #expect(f.gh.writes.isEmpty, "never adds crow:merge without a yes")
    }

    /// `leave` is the PR's own setting, Hold (crow#1977): the queue file keeps
    /// no list of its own, and a PR on Hold isn't asked about.
    @Test func leaveSetsHoldAndAPROnHoldIsNeverAskedAbout() async throws {
        let f = fixture([11, 14, 15], prs: [Self.holding(11), Self.pr(14, labels: []), Self.pr(15, labels: [])])
        let appState = f.appState
        f.controller.mergeSettingProvider = { $0.mergeSetting?.mode }
        f.controller.holdMerge = { id in
            let i = try #require(appState.sessions.firstIndex { $0.id == id })
            appState.sessions[i].mergeSetting = .chosen(.hold)
        }
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        await f.controller.tick()
        try await f.controller.perform(.leave, repo: "o/r", pr: 14)
        #expect(appState.sessions[1].mergeSetting?.mode == .hold)
        #expect(try f.store.load(repo: "o/r")?.manual == [])
        // The controller restarted: it has seen neither PR before.
        f.controller.runtimes["o/r"]?.seenManual = []
        await f.controller.tick()
        #expect(f.notices.notices.map(\.pr) == [15])
        await #expect(throws: Error.self) { try await f.controller.perform(.leave, repo: "o/r", pr: 99) }
    }

    /// Hold wins over a `crow:merge` still on the PR: it leaves the queue and
    /// its suite isn't started.
    @Test func aPROnHoldIsNeverQueuedWhateverItsLabels() async throws {
        let f = fixture([11, 12])
        f.appState.sessions[0].mergeSetting = .chosen(.hold)
        f.controller.mergeSettingProvider = { $0.mergeSetting?.mode }
        await f.controller.tick()
        #expect(f.gh.writes == ["add 12"])
        let state = try #require(f.controller.runtimes["o/r"]?.state)
        #expect(state.manualMerge.map(\.number) == [11])
    }

    // MARK: Off, stopped, fail closed

    @Test func offMeansNoReadsAndNoWrites() async throws {
        let f = fixture([11, 12, 16], prs: [Self.holding(11), Self.holding(16)])
        f.notices.enabled = false
        await f.controller.tick()
        #expect(f.gh.writes.isEmpty)
        guard case .object(let status) = f.controller.statusJSON() else { Issue.record(); return }
        #expect(status["enabled"] == .bool(false))
        #expect(status["repos"] == .array([]))
    }

    @Test func turningItOffMidAdvanceAddsNoLabel() async throws {
        let f = fixture([12])
        f.gh.behind["h12"] = 1
        f.gh.onUpdate[12] = ("h12b", ["Test"])
        await f.controller.tick()
        #expect(f.gh.writes == ["update 12"])
        f.notices.enabled = false
        await f.controller.tick()
        await f.controller.tick()
        #expect(f.gh.writes == ["update 12"], "off: the advance never finishes")
        // Back on: a fresh start, from what GitHub says now.
        f.notices.enabled = true
        await f.controller.tick()
        #expect(f.gh.writes == ["update 12", "add 12"])
    }

    @Test func aStoppedRepoGetsNoWrites() async throws {
        let f = fixture([11, 12, 16], prs: [Self.holding(11), Self.holding(16)])
        try await f.controller.perform(.stop, repo: "o/r", pr: nil)
        await f.controller.tick()
        #expect(f.gh.writes.isEmpty)
        try await f.controller.perform(.start, repo: "o/r", pr: nil)
        await f.controller.tick()
        #expect(f.gh.writes == ["remove 16"])
    }

    @Test func anUnreadableQueuedPRBlocksWrites() async throws {
        let f = fixture([11, 12, 16], prs: [Self.holding(11), Self.holding(16)])
        f.gh.unreadable = [12]
        await f.controller.tick()
        #expect(f.gh.writes.isEmpty)
    }

    @Test func aRepoWithoutTheConventionIsLeftAlone() async throws {
        let f = fixture([12])
        f.gh.prs[12]?.hasGate = false
        await f.controller.tick()
        #expect(f.gh.writes.isEmpty)
        guard case .object(let status) = f.controller.statusJSON(),
              case .array(let ignored) = status["ignored"] else { Issue.record(); return }
        #expect(ignored.count == 1)
    }

    @Test func aMalformedQueueFileBlocksWrites() async throws {
        let f = fixture([11, 12, 16], prs: [Self.holding(11), Self.holding(16)])
        try FileManager.default.createDirectory(at: f.store.directory, withIntermediateDirectories: true)
        try Data(#"{"repo": "o/r", "hold": "12"}"#.utf8).write(to: f.store.fileURL(repo: "o/r"))
        await f.controller.tick()
        #expect(f.gh.writes.isEmpty)
    }

    @Test func reviewAndCompletedSessionsAreNotTracked() {
        let f = fixture([12])
        let review = Session(name: "review", status: .active, kind: .review)
        let done = Session(name: "done", status: .completed, kind: .work)
        for s in [review, done] {
            f.appState.sessions.append(s)
            f.appState.links[s.id] = [SessionLink(
                sessionID: s.id, label: "PR", url: "https://github.com/o/r/pull/9\(s.name.count)", linkType: .pr)]
        }
        let (byRepo, _) = f.controller.trackedPRs()
        #expect(byRepo["o/r"]?.map(\.number) == [12])
    }

    /// A session set aside with no end time gets no automatic work, as a paused
    /// one didn't (crow#1987). The merge train reads the same list.
    @Test func heldSessionsAreNotTracked() {
        let f = fixture([12])
        func add(_ number: Int, _ change: (inout Session) -> Void) {
            var s = Session(name: "s-\(number)", status: .active, kind: .work)
            change(&s)
            f.appState.sessions.append(s)
            f.appState.links[s.id] = [SessionLink(
                sessionID: s.id, label: "PR", url: "https://github.com/o/r/pull/\(number)", linkType: .pr)]
        }
        add(13) { $0.snoozedUntil = SessionSnooze.indefiniteUntil }
        add(14) { $0.snoozedUntil = Date().addingTimeInterval(3600) }
        add(15) { $0.snoozedUntil = SessionSnooze.indefiniteUntil; $0.snoozedForIdle = true }
        let (byRepo, _) = f.controller.trackedPRs()
        #expect(byRepo["o/r"]?.map(\.number) == [12, 14, 15], "only the held one is left out")
    }

    @Test func prLinksWhoseRepoIsNotASlugAreNotTracked() {
        // The repo goes to `gh -F owner=…`, where a leading `@` reads a file.
        let f = fixture([12])
        for (i, url) in [
            "https://github.com/@etc/passwd/pull/1",
            "https://github.com/o/@r/pull/2",
            "https://github.com/o/r%20x/pull/3",
            "https://github.com/../r/pull/4",
        ].enumerated() {
            let s = Session(name: "bad-\(i)", status: .active, kind: .work)
            f.appState.sessions.append(s)
            f.appState.links[s.id] = [SessionLink(sessionID: s.id, label: "PR", url: url, linkType: .pr)]
        }
        let (byRepo, _) = f.controller.trackedPRs()
        #expect(Array(byRepo.keys) == ["o/r"])
        #expect(byRepo["o/r"]?.map(\.number) == [12])
    }

    final class RecordingShell: ShellRunner, @unchecked Sendable {
        var calls: [[String]] = []
        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            calls.append(args)
            return "{}"
        }
    }

    @Test func liveIONeverPassesANonSlugRepoToGh() async {
        let shell = RecordingShell()
        let io = CIQueueController.IO.live(shell: shell)
        for repo in ["@etc/passwd", "o/@r", "o", "o/r/x", "-R/x y"] {
            if case .success = await io.readPR(repo, 1) { Issue.record("read \(repo)") }
            #expect(await io.labeledOpen(repo) == nil)
            #expect(await io.behindBy(repo, "main", "abc") == nil)
            #expect(await io.addLabel(repo, 1, "ci:full") != nil)
            #expect(await io.removeLabel(repo, 1, "ci:full") != nil)
            #expect(await io.updateBranch(repo, 1) != nil)
        }
        #expect(shell.calls.isEmpty)
        _ = await io.updateBranch("o/r", 1)
        #expect(shell.calls == [["gh", "pr", "update-branch", "1", "-R", "o/r"]])
    }

    // MARK: The queue file

    @Test func queueFileWritesKeepUnknownFields() throws {
        let f = fixture([])
        try FileManager.default.createDirectory(at: f.store.directory, withIntermediateDirectories: true)
        try Data(#"{"repo": "O/R", "add": [5001], "note": "keep me"}"#.utf8).write(to: f.store.fileURL(repo: "o/r"))
        try f.store.update(repo: "o/r") { $0.hold = [7] }
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: f.store.fileURL(repo: "o/r"))) as? [String: Any]
        #expect(raw?["note"] as? String == "keep me")
        #expect(raw?["add"] as? [Int] == [5001])
        #expect(try f.store.load(repo: "o/r")?.hold == [7])
    }

    @Test func relabelAndLetRunOnlyTouchQueuedSessionPRs() async throws {
        let f = fixture([11, 12], prs: [Self.holding(11)])
        try f.store.update(repo: "o/r") { $0.holder = 11 }
        await f.controller.tick()
        await #expect(throws: CIQueueController.ActionError.self, "not a session PR") {
            try await f.controller.perform(.relabel, repo: "o/r", pr: 77)
        }
        await #expect(throws: CIQueueController.ActionError.self, "#11 holds: relabeling #12 would strip it") {
            try await f.controller.perform(.relabel, repo: "o/r", pr: 12)
        }
        await #expect(throws: CIQueueController.ActionError.self, "not a session PR") {
            try await f.controller.perform(.letRun, repo: "o/r", pr: 77)
        }
        #expect(f.gh.writes.isEmpty)
    }

    @Test func actionsValidateTheirInput() async {
        let f = fixture([])
        await #expect(throws: CIQueueController.ActionError.self) {
            try await f.controller.perform(.hold, repo: "o/r", pr: nil)
        }
        await #expect(throws: CIQueueController.ActionError.self) {
            try await f.controller.perform(.stop, repo: "../etc", pr: nil)
        }
    }
}
