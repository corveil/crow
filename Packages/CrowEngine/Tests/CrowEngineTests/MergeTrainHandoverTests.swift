import CrowCore
import CrowProvider
import Foundation
import Testing
@testable import CrowEngine

/// What the rest of crowd does in a repo where the merge train acts, and where
/// it doesn't (crow#1983): the auto-merge watcher, its `ci:full` for Ship PRs,
/// Merge PR, and the CI queue. Auto-rebase is in `AutoRebaseBehindOnlyTests`.
@Suite("Leaving a repo to the merge train (crow#1983)")
@MainActor
struct MergeTrainHandoverTests {
    typealias A = SessionAutonomyEngineTests

    final class Acting { var repos: [String] = [] }

    struct Fixture {
        let h: A.Harness
        let train: MergeTrain
        let acting: Acting
        var tracker: IssueTracker { h.tracker }

        @MainActor func evaluate(_ pr: PRRecord) -> AutoMergeController.AutoMergeOutcome {
            tracker.evaluateAutoMerge(session: h.session, byURL: [pr.url: pr])
        }
        @MainActor var verdict: AutoMergeState? { h.state.autoMergeState[h.session.id] }
        var addedLabel: Int { h.calls(with: "ci:full").filter { $0.contains("--add-label") }.count }
    }

    func fixture(
        acting: Bool = true, setting: SessionAutonomy? = .ship, workspaces: [WorkspaceInfo] = [],
        shell: A.ScriptedGitHub = A.ScriptedGitHub(latestReviewStates: ["APPROVED"])
    ) -> Fixture {
        let h = A.harness(setting: setting, workspaces: workspaces, shell: shell)
        shell.crowSession = h.session.id
        let box = Acting()
        box.repos = acting ? ["acme/tools"] : []
        let train = MergeTrain(
            appState: h.state,
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("handover-\(UUID().uuidString)"),
            shell: shell, enabledProvider: { false })
        train.tickAfterActions = false
        train.settingsProvider = { MergeTrainSettings(actingRepos: box.repos) }
        h.tracker.attach(train, autoRespond: nil)
        return Fixture(h: h, train: train, acting: box)
    }

    static func pr(
        status: String = "CLEAN", checks: String = "SUCCESS", approved: Bool = true, head: String = "abc1234",
        gate: Bool = false, failed: [String] = [], labels: [String] = ["crow:merge"]
    ) -> PRRecord {
        PRRecord(
            number: 42, url: A.prURL, state: "OPEN", mergeable: "MERGEABLE", mergeStateStatus: status,
            headRefName: "feature/x", headRefOid: head, baseRefName: "main", repoNameWithOwner: "acme/tools",
            labels: labels.map { LabelInfo(name: $0) }, checksState: checks, failedCheckNames: failed,
            latestReviewStates: approved ? ["APPROVED"] : [], approvedCommitOids: approved ? [head] : [],
            reviewsFetched: true, ciGatePresent: gate, hasNonGateTerminalNonSuccess: failed.count > 1)
    }

    /// Approved, and only its full suite is missing.
    static func awaitingSuite(
        head: String = "abc1234", approved: Bool = true, gate: Bool = true, failed: [String] = ["CI Gate"],
        labels: [String] = ["crow:merge"]
    ) -> PRRecord {
        pr(status: "BLOCKED", checks: "FAILURE", approved: approved, head: head, gate: gate, failed: failed,
           labels: labels)
    }

    // MARK: The auto-merge watcher

    @Test func whereTheTrainActsTheWatcherMergesUpdatesAndLabelsNothing() async throws {
        let f = fixture()
        let green = A.pr(latestReviewStates: ["APPROVED"])
        let behind = Self.pr(status: "BEHIND")
        for pr in [green, behind, Self.awaitingSuite()] {
            let outcome = f.evaluate(pr)
            #expect(outcome.dispatch == .none && outcome.skip == "#42:merge-train")
            #expect(f.verdict?.reason == "merge-train" && f.verdict?.phase == .stalled)
        }
        #expect(f.tracker.autoMergeInFlight.isEmpty && f.h.shell.writes.isEmpty)
        // Given back, the watcher merges on the next poll.
        f.acting.repos = []
        #expect(f.evaluate(green).dispatch == .directMerge)
        try await A.drain(f.h)
    }

    /// The operator turns the train on between the watcher's verdict and its
    /// write.
    @Test func anAttemptUnderWayGivesWay() async throws {
        let green = A.pr(latestReviewStates: ["APPROVED"])
        let behind = Self.pr(status: "BEHIND")
        for (pr, dispatch) in [(green, "directMerge"), (behind, "updateBranch"), (Self.awaitingSuite(), "fullSuite")] {
            let f = fixture(acting: false)
            #expect(f.evaluate(pr).dispatch.rawValue == dispatch)
            f.acting.repos = ["acme/tools"]
            try await A.drain(f.h)
            #expect(!f.h.shell.calls.contains {
                $0.starts(with: ["gh", "pr", "merge"]) || $0.starts(with: ["gh", "pr", "update-branch"])
                    || $0.contains("--add-label")
            }, "\(dispatch)")
            #expect(f.tracker.autoMergeInFlight.isEmpty)
            // Nothing is latched: given back, the same head is taken again.
            f.acting.repos = []
            #expect(f.evaluate(pr).dispatch.rawValue == dispatch)
            try await A.drain(f.h)
        }
    }

    /// The train has its own setting, so the watcher's switch doesn't make a
    /// PR on it read "off".
    @Test func withTheWatcherOffAPROnTheTrainDoesNotSayOff() {
        let f = fixture()
        f.tracker.autoMergeWatcherEnabledProvider = { false }
        let green = A.pr(latestReviewStates: ["APPROVED"])
        f.tracker.autoMerge.applyAutoMerge(viewerPRs: [green])
        #expect(f.verdict?.reason == "merge-train")
        f.acting.repos = []
        f.tracker.autoMerge.applyAutoMerge(viewerPRs: [green])
        #expect(f.verdict?.reason == "watcher-off")
    }

    @Test func aMergeByTheTrainIsRecordedLikeTheWatchers() {
        let f = fixture()
        var told: [Int] = []
        f.tracker.onAutoMergeEnabled = { _, _, number in told.append(number) }
        let pr = CIQueuePR(
            number: 42, url: A.prURL, title: "x", createdAt: Date(), head: "abc1234", headRef: "feature/x",
            review: "APPROVED")
        f.train.onMerged?(f.h.session.id, pr, false)
        #expect(f.verdict?.phase == .merged && told == [42])
        #expect(f.h.state.sessions[0].autoMergeEnabledAt != nil)
        // A session deleted meanwhile is no crash.
        f.train.onMerged?(UUID(), pr, true)
    }

    @Test func theTrainAsksWhoseCommitsAPRHas() async {
        let pr = CIQueuePR(
            number: 42, url: A.prURL, title: "x", createdAt: Date(), head: "abc1234", headRef: "feature/x",
            review: "APPROVED")
        let f = fixture()
        #expect(await f.train.crowAuthoredProvider(pr, f.h.session.id) == .success(true))
        f.h.shell.crowSession = nil
        #expect(await f.train.crowAuthoredProvider(pr, f.h.session.id) == .success(false))
        f.h.shell.failing = ["/commits"]
        guard case .failure = await f.train.crowAuthoredProvider(pr, f.h.session.id) else {
            return #expect(Bool(false), "an unreadable answer isn't a no")
        }
        guard case .failure = await f.train.crowAuthoredProvider(pr, UUID()) else { return #expect(Bool(false)) }
    }

    // MARK: ci:full where no train acts

    @Test func aShipPRThatLacksOnlyItsSuiteGetsTheLabelOncePerHead() async throws {
        let f = fixture(acting: false)
        #expect(f.evaluate(Self.awaitingSuite()).dispatch == .fullSuite)
        try await A.drain(f.h)
        #expect(f.addedLabel == 1)
        #expect(f.evaluate(Self.awaitingSuite()).dispatch == .none, "GitHub's reads lag the write")
        #expect(f.evaluate(Self.awaitingSuite(head: "def5678")).dispatch == .fullSuite)
        try await A.drain(f.h)
        #expect(f.addedLabel == 2)
    }

    @Test func nothingElseGetsTheLabel() async throws {
        let unapproved = Self.awaitingSuite(approved: false)
        let red = Self.awaitingSuite(failed: ["CI Gate", "Lint"])
        let labeled = Self.awaitingSuite(labels: ["crow:merge", "ci:full"])
        let noGate = Self.awaitingSuite(gate: false)
        for (pr, why) in [(unapproved, "unapproved"), (red, "red"), (labeled, "labeled"), (noGate, "no gate")] {
            let f = fixture(acting: false)
            #expect(f.evaluate(pr).dispatch == .none, "\(why)")
        }
        for setting in [SessionAutonomy.ask, .hold] {
            let f = fixture(acting: false, setting: setting)
            #expect(f.evaluate(Self.awaitingSuite()).dispatch == .none, "\(setting)")
        }
        // The CI queue adds it to this one while it is on.
        let queued = fixture(acting: false)
        queued.tracker.ciQueueEnabledProvider = { true }
        #expect(queued.evaluate(Self.awaitingSuite()).dispatch == .none)
    }

    @Test func theQueueTurnedOnMeanwhileKeepsTheWatcherFromAddingIt() async throws {
        let f = fixture(acting: false)
        _ = f.evaluate(Self.awaitingSuite())
        f.tracker.ciQueueEnabledProvider = { true }
        try await A.drain(f.h)
        #expect(f.addedLabel == 0)
    }

    /// PR #2049 review: the queue takes only the PRs of live, unheld work
    /// sessions on their own branch, so with it on the others got no label.
    @Test(arguments: ["completed", "job", "held", "another branch"])
    func theWatcherLabelsTheShipPRsTheQueueLeavesOut(which: String) async throws {
        let f = fixture(acting: false)
        f.tracker.ciQueueEnabledProvider = { true }
        #expect(f.evaluate(Self.awaitingSuite()).dispatch == .none, "the queue's own")
        let id = f.h.session.id
        switch which {
        case "completed": f.h.state.sessions[0].status = .completed
        case "job": f.h.state.sessions[0].kind = .job
        case "held":
            f.h.state.sessions[0].snoozedUntil = SessionSnooze.indefiniteUntil
            #expect(f.h.state.sessions[0].isHeld)
        default:
            f.h.state.worktrees[id] = [SessionWorktree(
                sessionID: id, repoName: "tools", repoPath: "/r", worktreePath: "/w", branch: "feature/other",
                isPrimary: true)]
        }
        #expect(f.evaluate(Self.awaitingSuite()).dispatch == .fullSuite)
        try await A.drain(f.h)
        #expect(f.addedLabel == 1)
    }

    @Test func aPRNoSessionWroteGetsNoLabelAndSaysWhy() async throws {
        let f = fixture(acting: false)
        f.h.shell.crowSession = nil
        _ = f.evaluate(Self.awaitingSuite())
        try await A.drain(f.h)
        #expect(f.addedLabel == 0 && f.verdict?.reason == "no-crow-session-trailer")
        #expect(f.evaluate(Self.awaitingSuite()).skip == "#42:no-crow-session-trailer")
    }

    @Test(arguments: [("HTTP 403: Must have admin rights", 3), ("HTTP 502: Bad Gateway", 6)])
    func aLabelThatFailsIsTriedAgain(error: String, tries: Int) async throws {
        let f = fixture(acting: false, shell: A.ScriptedGitHub(
            latestReviewStates: ["APPROVED"], failing: ["--add-label"], failureOutput: error))
        for _ in 0..<6 {
            _ = f.evaluate(Self.awaitingSuite())
            try await A.drain(f.h)
        }
        #expect(f.addedLabel == tries)
        #expect((f.verdict?.reason == "ci-full-not-added") == (tries == 3))
        guard tries == 3 else { return }
        #expect(f.verdict?.message.contains(error) == true && f.verdict?.permanent == true)
        // Retry forgets the count.
        f.h.shell.failing = []
        _ = f.tracker.autoMerge.clearAutoMergeLatches(sessionID: f.h.session.id, prURL: A.prURL)
        #expect(f.evaluate(Self.awaitingSuite()).dispatch == .fullSuite)
        try await A.drain(f.h)
        #expect(f.h.shell.labels.contains("ci:full"))
    }

    // MARK: Hold

    @Test(arguments: [true, false])
    func holdTakesTheLabelOffWhoeverDoesIt(acting: Bool) async throws {
        let f = fixture(
            acting: acting,
            shell: A.ScriptedGitHub(labels: ["crow:merge", "ci:full"], latestReviewStates: ["APPROVED"]))
        #expect(try await f.tracker.setMergeSetting(sessionID: f.h.session.id, to: .hold).isEmpty)
        #expect(f.h.shell.labels.isEmpty)
    }

    // MARK: Merge PR

    static func snapshot(
        state: String = "OPEN", draft: Bool = false, mergeable: String = "MERGEABLE", approved: Bool = true
    ) -> PRMergeSnapshot {
        var s = PRMergeSnapshot(number: 42, url: A.prURL, state: state)
        s.isDraft = draft
        s.mergeable = mergeable
        s.mergeStateStatus = "BLOCKED"
        s.checksState = "FAILURE"
        s.headRefOid = "abc1234def5678"
        s.headRefName = "feature/x"
        s.reviewsFetched = true
        if approved {
            s.reviewDecision = "APPROVED"
            s.latestReviewStates = ["APPROVED"]
            s.approvedCommitOids = ["abc1234def5678"]
        }
        return s
    }

    private func press(_ f: Fixture, _ s: PRMergeSnapshot, head: String? = nil, caller: UUID? = nil) async -> ManualMergeResult? {
        await f.tracker.putAtFrontOfTrain(
            sessionID: f.h.session.id, prURL: A.prURL, snapshot: s, expectedHeadSha: head, caller: caller)
    }

    @Test func mergePRSetsShipAndGoesToTheFront() async throws {
        let f = fixture(setting: .ask)
        guard case .onTrain(42, _)? = await press(f, Self.snapshot()) else { return #expect(Bool(false)) }
        #expect(f.h.setting?.mode == .ship)
        #expect(f.train.memory(of: "acme/tools")?.asked?.map(\.pr) == [42])
        #expect(!f.h.shell.calls.contains { $0.starts(with: ["gh", "pr", "merge"]) }, "the train merges it")
        try await A.drain(f.h)
    }

    @Test func mergePRWhereNoTrainActsIsNotHandedOver() async {
        let f = fixture(acting: false, setting: .ask)
        #expect(await press(f, Self.snapshot()) == nil)
        #expect(f.h.setting?.mode == .ask && f.h.shell.writes.isEmpty)
    }

    @Test func mergePRIsRefusedAtOnceForAPRTheTrainCouldNotTake() async {
        let cases: [(PRMergeSnapshot, String?, ManualMergeGate)] = [
            (Self.snapshot(state: "CLOSED"), nil, .notOpen),
            (Self.snapshot(draft: true), nil, .draft),
            (Self.snapshot(mergeable: "CONFLICTING"), nil, .conflicting),
            (Self.snapshot(), "another-head", .headChanged),
            (Self.snapshot(approved: false), nil, .notApproved),
        ]
        for (snapshot, head, gate) in cases {
            let f = fixture(setting: .ask)
            guard case .refusedByTrain(let got, let reason)? = await press(f, snapshot, head: head) else {
                #expect(Bool(false), "\(gate)")
                continue
            }
            #expect(got == gate && !reason.isEmpty)
            #expect(f.h.setting?.mode == .ask && f.h.shell.writes.isEmpty, "nothing changed")
            #expect(f.train.memory(of: "acme/tools")?.asked == nil)
        }
    }

    /// PR #2049 review: with no work session for the PR here, the click stays
    /// with the review session. The rule is the same.
    @Test(arguments: [SessionKind.review, .work])
    func mergePRNeedsAnApprovalOfTheNewestCommitWhicheverSessionIsClicked(kind: SessionKind) async {
        let f = fixture(setting: kind == .review ? nil : .ask)
        f.h.state.sessions[0].kind = kind
        var stale = Self.snapshot()
        stale.approvedCommitOids = ["0000000000000"]
        guard case .refusedByTrain(.notApproved, let why)? = await press(f, stale) else { return #expect(Bool(false)) }
        #expect(why.contains("earlier commit") && f.train.memory(of: "acme/tools")?.asked == nil)
        guard case .onTrain? = await press(f, Self.snapshot()) else { return #expect(Bool(false)) }
        #expect(f.train.memory(of: "acme/tools")?.asked?.map(\.pr) == [42])
    }

    @Test(arguments: ["ours", "not ours", "unreadable"])
    func inARepoThatMergesWithoutAReviewAPROfNobodyHereStillNeedsOne(whose: String) async {
        let f = fixture(setting: nil, workspaces: [
            WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/tools"]),
        ])
        f.h.state.sessions[0].kind = .review
        if whose == "not ours" { f.h.shell.crowSession = nil }
        if whose == "unreadable" { f.h.shell.failing = ["/commits"] }
        let unreviewed = await press(f, Self.snapshot(approved: false))
        if whose == "ours" {
            guard case .onTrain? = unreviewed else { return #expect(Bool(false)) }
        } else {
            guard case .refusedByTrain(.notApproved, _)? = unreviewed else { return #expect(Bool(false)) }
            #expect(f.train.memory(of: "acme/tools")?.asked == nil)
        }
        guard case .onTrain? = await press(f, Self.snapshot()) else { return #expect(Bool(false)) }
    }

    /// A session's own agent can't merge its Ask me PR by asking for Merge PR.
    @Test func aSessionCannotShipItselfWithMergePR() async {
        let f = fixture(setting: .ask)
        guard case .refusedByTrain(.mergeSetting, _)? = await press(f, Self.snapshot(), caller: f.h.session.id) else {
            return #expect(Bool(false))
        }
        #expect(f.h.setting?.mode == .ask && f.train.memory(of: "acme/tools")?.asked == nil)
    }

    // MARK: The CI queue

    @Test func theQueueLeavesAnActingRepoAlone() async throws {
        let q = CIQueueControllerTests()
        let f = q.fixture([1, 2], prs: [CIQueueControllerTests.holding(1), CIQueueControllerTests.holding(2)])
        var acting = true
        f.controller.trainActsProvider = { _ in acting }
        await f.controller.tick()
        #expect(f.gh.writes.isEmpty)
        await #expect(throws: (any Error).self) {
            try await f.controller.perform(.letRun, repo: "o/r", pr: 1)
        }
        acting = false
        await f.controller.tick()
        #expect(!f.gh.writes.isEmpty, "given back, it takes the second label off as before")
        #expect(try f.store.load(repo: "o/r")?.holder != nil)
        acting = true
        await f.controller.tick()
        #expect(try f.store.load(repo: "o/r")?.holder == nil, "what the train moves isn't the operator's doing")
    }
}
