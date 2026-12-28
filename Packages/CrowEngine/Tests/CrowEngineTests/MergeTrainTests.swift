import CrowCore
import CrowIPC
import CrowProvider
import Foundation
import Testing
@testable import CrowEngine

/// The merge train (crow#1978) against a fake GitHub: its order, its states,
/// what a restart, a moved head, an outside merge or `UNKNOWN` does to it, and
/// that in shadow it writes nothing. The simulator (`MergeTrainSimulatorTests`)
/// judges what a whole afternoon of it costs.
@Suite("MergeTrain (crow#1978)")
@MainActor
struct MergeTrainTests {
    /// GitHub, in memory. Every write is recorded; the test says what follows.
    final class FakeGitHub: @unchecked Sendable {
        var prs: [Int: CIQueuePR] = [:]
        var behind: [Int: Int?] = [:]
        var strict: Bool? = true
        /// Bases that need no up-to-date branches, whatever `strict` says.
        var looseBases: Set<String> = []
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var reads = 0
        var writes: [String] = []
        /// The write that fails, with ``error``.
        var failing: String?
        /// Not one that passes by itself.
        var error = "HTTP 403: Resource not accessible"
        /// Runs before a read of this PR is answered.
        var onRead: ((Int) -> Void)?

        var io: MergeTrain.IO {
            .init(
                readPR: { _, n in
                    self.reads += 1
                    self.onRead?(n)
                    return self.answer(n).map { .success($0) } ?? .failure(CIQueueIOError("HTTP 502"))
                },
                labeledOpen: { _ in
                    self.prs.values.filter { $0.isOpen && $0.fullLabel }.map { CIQueueForeignPR(number: $0.number) }
                },
                behindBy: { _, _, sha in
                    self.prs.values.first { $0.head == sha }.flatMap { self.behind[$0.number] ?? 0 }
                },
                requiresUpToDate: { _, base in self.looseBases.contains(base) ? false : self.strict },
                now: { self.now })
        }

        /// An approval is of the current head, unless the test says which
        /// commit it was given on (`approvedCommitOids`).
        private func answer(_ n: Int) -> CIQueuePR? {
            guard var pr = prs[n] else { return nil }
            pr.reviewsFetched = true
            if pr.review == "APPROVED", pr.approvedCommitOids.isEmpty {
                pr.approvedCommitOids = [pr.head]
                if pr.latestReviewStates.isEmpty { pr.latestReviewStates = ["APPROVED"] }
            }
            return pr
        }

        var actuator: MergeTrain.Actuator {
            @Sendable func write(_ what: String, _ n: Int, _ change: () -> Void) -> CIQueueIOError? {
                writes.append("\(what) \(n)")
                if what == failing { return CIQueueIOError(error) }
                change()
                return nil
            }
            return .init(
                addLabel: { _, n in write("label", n) { self.label(n, .pending) } },
                removeLabel: { _, n in write("unlabel", n) { self.unlabel(n) } },
                updateBranch: { _, n in write("update", n) { self.behind[n] = 0; self.push(n) } },
                merge: { _, n, _ in write("merge", n) { self.merge(n) } })
        }

        func label(_ n: Int, _ state: CIQueueRunState) {
            if prs[n]?.fullLabel != true {
                prs[n]?.labels.append(CIGateConvention.fullSuiteLabel)
                prs[n]?.labeledAt = now
            }
            suite(n, state)
        }

        func unlabel(_ n: Int) {
            prs[n]?.labels.removeAll { $0 == CIGateConvention.fullSuiteLabel }
            prs[n]?.unlabeledAt = now
            prs[n]?.run = nil
        }

        func suite(_ n: Int, _ state: CIQueueRunState) {
            let started = prs[n]?.run?.createdAt ?? now
            let done = state != .running && state != .pending
            prs[n]?.run = CIQueueRun(
                state: state, createdAt: started, completedAt: done ? now : nil,
                failedChecks: state == .failure ? ["Lint"] : [])
            prs[n]?.checksState = state == .success ? "SUCCESS" : state == .failure ? "FAILURE" : "PENDING"
            prs[n]?.mergeState = state == .success ? "CLEAN" : "BLOCKED"
        }

        /// A new head; a labeled PR's suite starts over on it.
        func push(_ n: Int) {
            prs[n]?.head += "+"
            guard prs[n]?.fullLabel == true else { return }
            prs[n]?.run = nil
            suite(n, .running)
        }

        func merge(_ n: Int) {
            prs[n]?.state = "MERGED"
            prs[n]?.mergedAt = now
            for other in prs.keys where other != n { behind[other] = ((behind[other] ?? 0) ?? 0) + 1 }
        }
    }

    let gh = FakeGitHub()
    let appState = AppState()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("merge-train-\(UUID().uuidString)")
    final class Box {
        var on = true
        var acting = ["o/r"]
        var settings: [UUID: SessionAutonomy] = [:]
        var sessions: [Int: UUID] = [:]
    }
    let box = Box()

    /// An open PR of its own session: approved, unlabeled, in a repo with the
    /// CI Gate, older the lower its number.
    static func pr(_ n: Int, review: String = "APPROVED") -> CIQueuePR {
        CIQueuePR(
            number: n, url: "https://github.com/o/r/pull/\(n)", title: "PR \(n)",
            createdAt: Date(timeIntervalSince1970: 1_790_000_000 + Double(n)), head: "h\(n)", headRef: "b\(n)",
            review: review, mergeState: "BLOCKED", labels: ["crow:merge"], hasGate: true, headRuns: 1,
            headWorkflows: ["Test"], gatedWorkflows: ["Test"], checksState: "FAILURE")
    }

    func add(_ n: Int, _ setting: SessionAutonomy? = .ship, review: String = "APPROVED") {
        let s = Session(name: "r-\(n)", status: .active, kind: .work)
        appState.sessions.append(s)
        appState.links[s.id] = [SessionLink(
            sessionID: s.id, label: "PR #\(n)", url: "https://github.com/o/r/pull/\(n)", linkType: .pr)]
        appState.worktrees[s.id] = [SessionWorktree(
            sessionID: s.id, repoName: "r", repoPath: "/r", worktreePath: "/r-\(n)", branch: "b\(n)", isPrimary: true)]
        box.settings[s.id] = setting
        box.sessions[n] = s.id
        gh.prs[n] = Self.pr(n, review: review)
    }

    func train(acting: Bool) -> MergeTrain {
        let train = MergeTrain(
            appState: appState, directory: directory, io: gh.io, actuator: acting ? gh.actuator : nil,
            enabledProvider: { [box] in box.on })
        train.settingsProvider = { [box] in MergeTrainSettings(actingRepos: acting && box.on ? box.acting : []) }
        train.tickAfterActions = false
        train.mergeSettingProvider = { [box] in box.settings[$0.id] }
        train.mergeGateRulesProvider = { _, _ in .approvedOnly }
        return train
    }

    func cars(_ train: MergeTrain) -> [MergeTrain.Car] { train.repos["o/r"]?.cars ?? [] }
    func state(_ train: MergeTrain, _ n: Int) -> MergeTrainState? { cars(train).first { $0.pr.number == n }?.need.state }
    func planned(_ train: MergeTrain, _ n: Int) -> [MergeTrainLog.Row.Kind] {
        train.log.rows.filter { $0.pr == n && $0.side == .planned }.map(\.kind)
    }

    /// Later, and one pass.
    func tick(_ train: MergeTrain, after seconds: TimeInterval = 60) async {
        gh.now += seconds
        await train.tick()
    }

    // MARK: Who is on it

    @Test func onlyShipPRsAreOnTheTrainApprovedOnesFirst() async {
        add(1, review: "REVIEW_REQUIRED")
        add(2)
        add(3, .hold)
        add(4, .ask)
        add(5, nil)
        add(6)
        let train = train(acting: true)
        await tick(train)
        #expect(cars(train).map(\.pr.number) == [2, 6, 1])
        #expect(cars(train).map(\.need.state) == [.testing, .ready, .queued])
        #expect(gh.writes == ["label 2"])
    }

    @Test func inShadowAPRFromAnotherBranchThanItsSessionsIsNotOnIt() async {
        add(1)
        gh.prs[1]?.headRef = "someone-elses"
        let train = train(acting: false)
        await tick(train)
        #expect(cars(train).isEmpty && gh.writes.isEmpty)
    }

    @Test func offItReadsNothing() async {
        add(1)
        box.on = false
        let train = train(acting: true)
        await tick(train)
        #expect(gh.reads == 0 && gh.writes.isEmpty && train.log.rows.isEmpty)
        #expect(train.statusJSON().objectValue?["enabled"] == .bool(false))
    }

    // MARK: One at a time

    @Test func oneCarIsUpdatedTestedAndMergedAtATime() async {
        add(1)
        add(2)
        gh.behind = [1: 2]
        let train = train(acting: true)
        await tick(train)
        #expect(state(train, 1) == .updating && gh.writes == ["update 1"])
        await tick(train)
        #expect(state(train, 1) == .testing && gh.writes == ["update 1", "label 1"])
        gh.suite(1, .running)
        await tick(train)
        #expect(state(train, 1) == .testing && state(train, 2) == .ready)
        gh.suite(1, .success)
        await tick(train)
        #expect(gh.writes == ["update 1", "label 1", "merge 1"])
        await tick(train)
        #expect(cars(train).map(\.pr.number) == [2])
        #expect(gh.writes.last == "update 2")
        #expect(train.log.rows.contains { $0.pr == 1 && $0.kind == .merged })
        guard case .array(let merged)? = train.statusJSON().arrayRepo?["merged"] else { return #expect(Bool(false)) }
        #expect(merged.count == 1)
    }

    @Test func aRepoThatNeedsNoUpToDateBranchesSkipsUpdatingAndTurns() async {
        add(1)
        add(2)
        gh.strict = false
        gh.behind = [1: 3, 2: 3]
        let train = train(acting: true)
        await tick(train)
        #expect(gh.writes == ["label 1", "label 2"])
        gh.suite(1, .success)
        gh.suite(2, .success)
        await tick(train)
        #expect(gh.writes == ["label 1", "label 2", "merge 1", "merge 2"])
    }

    /// Without the CI Gate and off a strict base, there is nothing to update
    /// or to test: it goes from ready to merging.
    @Test func withoutACIGateAReadyPRJustMerges() async {
        add(1)
        gh.strict = false
        gh.prs[1]?.hasGate = false
        gh.prs[1]?.checksState = "SUCCESS"
        gh.prs[1]?.mergeState = "CLEAN"
        let train = train(acting: true)
        await tick(train)
        #expect(gh.writes == ["merge 1"])
        #expect(planned(train, 1) == [.merge])
    }

    @Test func anUnknownBaseRuleCountsAsStrict() async {
        add(1)
        gh.strict = nil
        gh.behind = [1: 1]
        await tick(train(acting: true))
        #expect(gh.writes == ["update 1"])
    }

    @Test func aSecondLabeledSuiteIsTakenOffTheCarWithoutTheTurn() async {
        add(1)
        add(2)
        gh.label(1, .running)
        gh.label(2, .running)
        let train = train(acting: true)
        await tick(train)
        #expect(gh.writes == ["unlabel 2"])
    }

    // MARK: Needs you

    @Test func aConflictOrARedSuiteGivesTheTurnToTheNext() async {
        for stop in [MergeTrainStop.conflict, .redChecks] {
            let test = MergeTrainTests()
            test.add(1)
            test.add(2)
            let train = test.train(acting: true)
            await test.tick(train)
            #expect(test.gh.writes == ["label 1"])
            if stop == .conflict { test.gh.prs[1]?.mergeable = "CONFLICTING" } else { test.gh.suite(1, .failure) }
            await test.tick(train)
            let car = test.cars(train).first { $0.pr.number == 1 }
            #expect(car?.need.state == .needsYou && car?.need.stop == stop)
            #expect(test.cars(train).first?.pr.number == 2)
            #expect(test.gh.writes.contains("label 2"))
            #expect(!test.gh.writes.contains("update 1"), "content is the agent's to fix")
        }
    }

    @Test func aStaleApprovalNeedsYouAndIsNeverMerged() async {
        add(1)
        gh.label(1, .success)
        gh.prs[1]?.reviewsFetched = true
        gh.prs[1]?.latestReviewStates = ["APPROVED"]
        gh.prs[1]?.approvedCommitOids = ["an-older-head"]
        let train = MergeTrain(
            appState: appState, directory: directory, io: gh.io, actuator: gh.actuator, enabledProvider: { true })
        train.settingsProvider = { MergeTrainSettings(actingRepos: ["o/r"]) }
        train.mergeSettingProvider = { _ in .ship }
        train.mergeGateRulesProvider = { _, _ in MergeGateRules(approval: .unattended) }
        for _ in 0..<3 { await tick(train) }
        #expect(cars(train).first?.need.stop == .staleApproval)
        #expect(gh.writes.isEmpty)
    }

    // MARK: Restart

    /// Each state, reached by a train that then stops. The next one, on the
    /// same files, says the same and takes no step twice.
    @Test func aRestartGoesOnInEveryState() async {
        let setups: [(MergeTrainState, (MergeTrainTests) -> Void)] = [
            (.queued, { $0.gh.prs[1]?.review = "REVIEW_REQUIRED" }),
            (.updating, { t in
                t.gh.behind = [1: 1]
                // GitHub took the update, and doesn't show it yet.
                t.gh.failing = nil
                t.gh.onRead = { _ in t.gh.behind = [1: 1]; t.gh.prs[1]?.head = "h1" }
            }),
            (.testing, { _ in }),
            (.testing, { $0.gh.label(1, .running) }),
            (.needsYou, { $0.gh.prs[1]?.mergeable = "CONFLICTING" }),
            (.needsYou, { $0.gh.label(1, .failure) }),
        ]
        for (state, setUp) in setups {
            let test = MergeTrainTests()
            test.add(1)
            test.add(2, review: "REVIEW_REQUIRED")
            setUp(test)
            let first = test.train(acting: true)
            await test.tick(first)
            #expect(test.state(first, 1) == state)
            let (writes, rows) = (test.gh.writes, first.log.rows.count)
            first.log.flush()

            let second = test.train(acting: true)
            await test.tick(second, after: 15)
            #expect(test.state(second, 1) == state)
            #expect(test.gh.writes == writes, "\(state): a step taken twice")
            #expect(second.log.rows.filter { $0.side == .planned }.count
                    == first.log.rows.filter { $0.side == .planned }.count, "\(state)")
            #expect(second.log.rows.count >= rows)
        }
    }

    @Test func aRestartWhileMergingFindsItMergedAndMovesOn() async {
        add(1)
        add(2)
        gh.label(1, .success)
        let first = train(acting: true)
        await tick(first)
        #expect(gh.writes == ["merge 1"])
        #expect(state(first, 1) == .merging)
        first.log.flush()
        let second = train(acting: true)
        await tick(second, after: 15)
        #expect(second.log.rows.contains { $0.pr == 1 && $0.kind == .merged })
        #expect(cars(second).map(\.pr.number) == [2])
        #expect(gh.writes == ["merge 1", "update 2"])
    }

    @Test func theTurnSurvivesARestart() async {
        add(1)
        add(2)
        // 2 is being tested when 1, which is older, becomes ready.
        gh.prs[1]?.review = "REVIEW_REQUIRED"
        let first = train(acting: true)
        await tick(first)
        #expect(gh.writes == ["label 2"])
        gh.prs[1]?.review = "APPROVED"
        first.log.flush()
        let second = train(acting: true)
        await tick(second)
        #expect(cars(second).first?.pr.number == 2)
        #expect(gh.writes == ["label 2"])
    }

    // MARK: Things that move

    @Test func aHeadThatMovesMidSuiteIsTestedAgainNotMerged() async {
        add(1)
        let train = train(acting: true)
        await tick(train)
        gh.suite(1, .running)
        gh.push(1)
        await tick(train)
        #expect(state(train, 1) == .testing)
        #expect(gh.writes == ["label 1"], "the label is on: the push started the suite")
        #expect(planned(train, 1).count { $0 == .suite } == 2)
        #expect(train.log.rows.contains { $0.kind == .newHead })
    }

    @Test func aHeadThatMovesRightBeforeTheMergeIsNotMerged() async {
        add(1)
        gh.label(1, .success)
        var reads = 0
        gh.onRead = { [gh] _ in
            reads += 1
            if reads == 2 { gh.push(1) }
        }
        let train = train(acting: true)
        await tick(train)
        #expect(gh.writes.isEmpty)
        #expect(planned(train, 1).contains(.mergeRefused) && !planned(train, 1).contains(.merge))
    }

    @Test func aGateThatFailsRightBeforeTheMergeStopsIt() async {
        add(1)
        gh.label(1, .success)
        var reads = 0
        gh.onRead = { [gh] _ in
            reads += 1
            if reads == 2 { gh.prs[1]?.review = "CHANGES_REQUESTED" }
        }
        let train = train(acting: false)
        await tick(train)
        await tick(train)
        #expect(planned(train, 1).count { $0 == .mergeRefused } == 1)
        #expect(!planned(train, 1).contains(.merge))
    }

    @Test func anOutsideMergeMidSuiteUpdatesTheCarAtOnce() async {
        add(1)
        add(2)
        let train = train(acting: true)
        await tick(train)
        gh.suite(1, .running)
        gh.merge(2)
        await tick(train)
        #expect(gh.writes == ["label 1", "update 1"])
        #expect(state(train, 1) == .updating)
        await tick(train)
        // The suite the merge cost is not the train's own.
        let suites = train.log.rows.filter { $0.pr == 1 && $0.kind == .suite }
        #expect(suites.map { $0.forced ?? false } == [false, true])
    }

    /// A PR stacked on this one, or one into a release branch, can't put it
    /// behind: a suite after that merge is the plan's own.
    @Test func aMergeIntoAnotherBaseForcesNoSuite() async {
        for (base, loose) in [("b1", true), ("release", false)] {
            let test = MergeTrainTests()
            let gh = test.gh
            test.add(1)
            test.add(2)
            gh.prs[2]?.base = base
            if loose { gh.looseBases = [base] }
            let train = test.train(acting: false)
            await test.tick(train)
            gh.label(1, .running)
            await test.tick(train)
            gh.merge(2)
            gh.behind = [:]
            gh.push(1)
            await test.tick(train)
            await test.tick(train)
            let suites = train.log.rows.filter { $0.pr == 1 && $0.kind == .suite }
            #expect(suites.map { $0.forced ?? false } == [false, false], "\(base)")
            #expect(train.log.rows.contains { $0.pr == 2 && $0.kind == .merged })
        }
    }

    /// A state that is only kept while GitHub can't say plans no suite for a
    /// head that came meanwhile.
    @Test func aNewHeadGitHubCannotJudgeYetPlansNoSuite() async {
        for compareFails in [true, false] {
            let test = MergeTrainTests()
            let gh = test.gh
            test.add(1)
            let train = test.train(acting: false)
            await test.tick(train)
            #expect(test.planned(train, 1).count { $0 == .suite } == 1)
            gh.push(1)
            if compareFails { gh.behind = [1: Int?.none] } else { gh.prs[1]?.mergeable = "UNKNOWN" }
            await test.tick(train)
            #expect(test.state(train, 1) == .testing)
            #expect(test.planned(train, 1).count { $0 == .suite } == 1, "compare fails: \(compareFails)")
            gh.behind = [:]
            gh.prs[1]?.mergeable = "MERGEABLE"
            await test.tick(train)
            #expect(test.planned(train, 1).count { $0 == .suite } == 2)
        }
    }

    @Test func unknownTakesNoStepAndKeepsTheState() async {
        add(1)
        let train = train(acting: true)
        await tick(train)
        gh.suite(1, .success)
        gh.prs[1]?.mergeState = "UNKNOWN"
        await tick(train)
        #expect(state(train, 1) == .testing && gh.writes == ["label 1"])
        gh.prs[1]?.mergeState = "CLEAN"
        gh.prs[1]?.mergeable = "UNKNOWN"
        await tick(train)
        #expect(state(train, 1) == .testing && gh.writes == ["label 1"])
        gh.prs[1]?.mergeable = "MERGEABLE"
        await tick(train)
        #expect(gh.writes == ["label 1", "merge 1"])
    }

    @Test func aFrontThatCannotBeReadStopsEveryStep() async {
        add(1)
        add(2)
        let train = train(acting: true)
        await tick(train)
        let one = gh.prs.removeValue(forKey: 1)
        await tick(train)
        #expect(gh.writes == ["label 1"])
        gh.prs[1] = one
        await tick(train)
        #expect(cars(train).first?.pr.number == 1)
    }

    @Test func aSuiteOutsideTheTrainIsWaitedForAndNotForever() async {
        add(1)
        gh.prs[9] = Self.pr(9)
        gh.label(9, .running)
        let train = train(acting: true)
        await tick(train)
        #expect(gh.writes.isEmpty && state(train, 1) == .ready)
        await tick(train, after: train.timing.yield)
        #expect(gh.writes == ["label 1"])
    }

    /// One on Ask me isn't on the train, and may merge. A held one won't.
    @Test func aSuiteOnYourOwnPROffTheTrainIsWaitedForUnlessItIsHeld() async {
        for (setting, waits) in [(SessionAutonomy.ask, true), (.hold, false)] {
            let test = MergeTrainTests()
            test.add(1)
            test.add(2, setting)
            test.gh.label(2, .running)
            let train = test.train(acting: true)
            await test.tick(train)
            #expect(test.gh.writes == (waits ? [] : ["label 1"]), "\(setting)")
            await test.tick(train, after: train.timing.yield)
            #expect(test.gh.writes == ["label 1"], "\(setting)")
        }
    }

    @Test func aRelabelThatNeverHelpsIsGivenUpAndTheNextCarGoes() async {
        add(1)
        add(2)
        gh.label(1, .skipped)
        let train = train(acting: true)
        for _ in 0..<30 where !gh.writes.contains("label 2") {
            await tick(train, after: 130)
            // The suite skips again each time.
            if gh.prs[1]?.run?.state == .pending { gh.suite(1, .skipped) }
        }
        #expect(gh.writes.count { $0 == "label 1" } == train.timing.attempts)
        #expect(gh.writes.last == "label 2")
        #expect(cars(train).first { $0.pr.number == 1 }?.hasTurn == false)
    }

    @Test func aStepThatKeepsFailingIsGivenUpAndTheNextCarGoes() async {
        add(1)
        add(2)
        gh.failing = "label"
        let train = train(acting: true)
        for _ in 0..<train.timing.attempts { await tick(train) }
        #expect(gh.writes == Array(repeating: "label 1", count: train.timing.attempts))
        gh.failing = nil
        await tick(train)
        #expect(gh.writes.last == "label 2")
        #expect(cars(train).first { $0.pr.number == 1 }?.hasTurn == false)
    }

    // MARK: Shadow

    @Test func inShadowEachStepIsPlannedOnceAndNoneTaken() async {
        add(1)
        add(2)
        gh.behind = [1: 1]
        let train = train(acting: false)
        #expect(!train.acts(in: "o/r"))
        for _ in 0..<3 { await tick(train) }
        #expect(planned(train, 1) == [.turn, .update])
        // Someone else updates, labels and merges it.
        gh.behind = [:]
        gh.push(1)
        await tick(train)
        #expect(planned(train, 1) == [.turn, .update, .suite, .addLabel])
        gh.label(1, .running)
        await tick(train)
        gh.suite(1, .success)
        await tick(train)
        #expect(planned(train, 1).last == .merge)
        gh.merge(1)
        await tick(train)
        #expect(gh.writes.isEmpty)
        #expect(train.log.rows.filter { $0.pr == 1 && $0.side == .happened }.map(\.kind)
                == [.newHead, .labelAdded, .suiteStarted, .suitePassed, .merged])

        let one = MergeTrainComparison.all(train.log.rows, since: .distantPast).first?.prs.first
        #expect(one?.outcome == .asPlanned)
        #expect(one?.plannedSuites == 1 && one?.suites == 1)
    }

    /// Nobody takes the steps it plans, so it doesn't wait for one forever.
    @Test func inShadowAStepNobodyTakesLetsTheNextCarGo() async {
        add(1)
        add(2)
        let train = train(acting: false)
        await tick(train)
        await tick(train, after: MergeTrain.shadowPatience)
        #expect(planned(train, 1).contains(.steppedAside))
        #expect(planned(train, 2).contains(.addLabel))
    }

    /// Approved and left alone: each car is passed over once, then the
    /// log is quiet until something changes.
    @Test func inShadowCarsNobodyActsOnDoNotTradeTheTurn() async {
        for n in 1...3 { add(n) }
        let train = train(acting: false)
        for _ in 0..<150 { await tick(train) }
        #expect(train.log.rows.filter { $0.kind == .steppedAside }.map(\.pr) == [1, 2])
        #expect(cars(train).first?.pr.number == 3)
        let quiet = train.log.rows.count

        // 1 gets its label at last, so the train goes back to it.
        gh.label(1, .running)
        await tick(train)
        #expect(cars(train).first?.pr.number == 1 && state(train, 1) == .testing)
        gh.suite(1, .success)
        await tick(train)
        #expect(planned(train, 1).last == .merge)
        // A merge puts the rest behind: each is planned again, once.
        gh.merge(1)
        for _ in 0..<150 { await tick(train) }
        #expect(planned(train, 2).count { $0 == .update } == 1 && planned(train, 3).count { $0 == .update } == 1)
        #expect(train.log.rows.count < quiet + 20)
    }

    /// An approval is what a stale PR waits for, and with no label the rest
    /// of it reads the same before and after.
    @Test func inShadowAReapprovedCarGetsTheTurnBack() async {
        for updated in [true, false] {
            let test = MergeTrainTests()
            let gh = test.gh
            test.add(1)
            test.add(2)
            if updated { gh.behind = [1: 1] }
            let train = test.train(acting: false)
            await test.tick(train)
            if updated { gh.behind = [:]; gh.push(1) }
            gh.prs[1]?.review = "REVIEW_REQUIRED"
            for _ in 0..<15 { await test.tick(train) }
            #expect(test.cars(train).first?.pr.number == 2, "updated: \(updated)")
            gh.prs[1]?.review = "APPROVED"
            for _ in 0..<40 { await test.tick(train) }
            #expect(test.cars(train).first?.pr.number == 1, "updated: \(updated)")
            #expect(test.planned(train, 1).contains(.addLabel), "updated: \(updated)")
        }
    }

    /// It was idle and approved when it gave up the turn, so it ends as it was.
    @Test func inShadowAnApprovalLostAndGivenBackIsAChange() async {
        add(1)
        add(2)
        let train = train(acting: false)
        for _ in 0..<90 { await tick(train) }
        #expect(cars(train).first?.pr.number == 2)
        gh.prs[1]?.review = "REVIEW_REQUIRED"
        await tick(train)
        #expect(cars(train).first?.pr.number == 2)
        gh.prs[1]?.review = "APPROVED"
        await tick(train)
        #expect(cars(train).first?.pr.number == 1)
    }

    /// The simulator runs with writes on, so it never sees how the turn moves in
    /// shadow. Here anything happens to three PRs for a while, and then nothing:
    /// each one that could go must have had its next step planned, and the log
    /// must go quiet.
    @Test func inShadowWhateverHappensEveryReadyCarIsPlanned() async {
        for seed in 1...20 as ClosedRange<UInt64> {
            var random = SplitMix(state: seed)
            let test = MergeTrainTests()
            let gh = test.gh
            for n in 1...3 { test.add(n) }
            let train = test.train(acting: false)
            var story: [String] = []
            for _ in 0..<14 {
                let n = Int.random(in: 1...3, using: &random)
                let event = Int.random(in: 0..<9, using: &random)
                story.append("\(event):\(n)")
                switch event {
                case 0: gh.prs[n]?.review = "REVIEW_REQUIRED"
                case 1, 2: gh.prs[n]?.review = "APPROVED"
                case 3: gh.label(n, .running)
                case 4: gh.unlabel(n)
                case 5: if gh.prs[n]?.run?.state == .running { gh.suite(n, .success) }
                case 6: gh.push(n)
                case 7: gh.behind[n] = 0; gh.push(n)
                // A merge outside the train.
                default: for other in 1...3 { gh.behind[other] = ((gh.behind[other] ?? 0) ?? 0) + 1 }
                }
                for _ in 0..<[1, 2, 8].randomElement(using: &random)! { await test.tick(train, after: 300) }
            }
            // A suite that never ends would rightly keep the turn.
            for n in 1...3 where gh.prs[n]?.run?.state == .running { gh.suite(n, .success) }
            for _ in 0..<48 { await test.tick(train, after: 300) }
            for car in test.cars(train) where car.need.state != .queued && car.need.stop == nil {
                let pr = car.pr
                let due: MergeTrainLog.Row.Kind? = ((gh.behind[pr.number] ?? 0) ?? 0) > 0 ? .update
                    : !pr.fullLabel ? .addLabel : pr.run?.state == .success ? .merge : nil
                guard let due else { continue }
                #expect(train.log.rows.contains { $0.pr == pr.number && $0.head == pr.head && $0.kind == due },
                        "seed \(seed): #\(pr.number) is due \(due) after \(story.joined(separator: " "))")
            }
            let rows = train.log.rows.count
            for _ in 0..<24 { await test.tick(train, after: 300) }
            #expect(train.log.rows.count == rows, "seed \(seed) isn't quiet after \(story.joined(separator: " "))")
        }
    }

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    @Test func inShadowTheTurnLastsTheWholePatienceTheSecondTimeToo() async {
        add(1)
        add(2)
        let train = train(acting: false)
        await tick(train)
        await tick(train, after: MergeTrain.shadowPatience)
        #expect(cars(train).first?.pr.number == 2)
        // It changed, but still needs the label planned half an hour ago.
        gh.prs[1]?.checksState = "PENDING"
        await tick(train, after: MergeTrain.shadowPatience)
        #expect(cars(train).first?.pr.number == 1)
        await tick(train, after: MergeTrain.shadowPatience - 60)
        #expect(cars(train).first?.pr.number == 1)
    }

    /// A merge outside the train puts the car everything stopped at behind.
    @Test func inShadowANewStepForTheLastCarLooksAtTheOthersAgain() async {
        add(1)
        add(2)
        let train = train(acting: false)
        for _ in 0..<130 { await tick(train) }
        #expect(cars(train).first?.pr.number == 2)
        gh.behind = [1: 1, 2: 1]
        for _ in 0..<130 { await tick(train) }
        #expect(planned(train, 2).contains(.update) && planned(train, 1).contains(.update))
        #expect(train.log.rows.count { $0.kind == .steppedAside } <= 4)
    }

    private func compared(_ train: MergeTrain) -> MergeTrainComparison.PR? {
        MergeTrainComparison.all(train.log.rows, since: .distantPast).first?.prs.first
    }

    /// Its suite passed before it was approved, so the plan starts at the
    /// merge. In charge the train would have paid for that suite.
    @Test func aSuiteThatPassedBeforeTheTurnIsCountedAsPlanned() async {
        add(1, review: "REVIEW_REQUIRED")
        gh.label(1, .success)
        let train = train(acting: false)
        await tick(train)
        #expect(planned(train, 1).isEmpty)
        gh.prs[1]?.review = "APPROVED"
        await tick(train)
        gh.merge(1)
        await tick(train)
        let one = compared(train)
        #expect(one?.outcome == .asPlanned && one?.plannedSuites == 1 && one?.suites == 1)
    }

    @Test func aRunThatSkippedIsNoSuite() async {
        add(1)
        add(2)
        // 1 is first seen skipped; 2 looks like it runs for a moment.
        gh.label(1, .skipped)
        gh.label(2, .running)
        let train = train(acting: false)
        await tick(train)
        gh.suite(2, .skipped)
        for _ in 0..<3 { await tick(train) }
        let prs = MergeTrainComparison.all(train.log.rows, since: .distantPast).first?.prs
        #expect(prs?.map(\.number) == [2] && prs?.first?.suites == 0)
        #expect(train.log.rows.filter { $0.pr == 1 && $0.side == .happened }.isEmpty)
        // Run again, it is one.
        gh.suite(2, .running)
        await tick(train)
        #expect(MergeTrainComparison.all(train.log.rows, since: .distantPast).first?.prs.last?.suites == 1)
    }

    @Test func aMergePlannedForAnEarlierCommitIsNotAsPlanned() async {
        add(1)
        gh.label(1, .success)
        let train = train(acting: false)
        await tick(train)
        #expect(planned(train, 1).last == .merge)
        gh.push(1)
        gh.prs[1]?.review = "REVIEW_REQUIRED"
        gh.suite(1, .success)
        await tick(train)
        gh.merge(1)
        await tick(train)
        // The push ran a suite on the train's label, so it did test that head.
        #expect(compared(train)?.outcome == .early && compared(train)?.plannedSuites == 2)
        #expect(compared(train)?.plannedMergeAt == nil)
    }

    /// The train's own update makes the approval stale, and `ci:full` stays
    /// on, so its suite runs while the car waits for a review.
    @Test func aSuiteThatRunsWhileTheApprovalIsStaleIsCountedAsPlanned() async {
        for acting in [true, false] {
            let test = MergeTrainTests()
            let gh = test.gh
            test.add(1)
            gh.label(1, .success)
            gh.behind = [1: 1]
            let train = test.train(acting: acting)
            /// The branch is updated, by the train or by somebody else.
            func update() async {
                await test.tick(train)
                #expect(test.planned(train, 1).last == .update)
                if !acting { gh.behind = [1: 0]; gh.push(1) }
                gh.prs[1]?.review = "REVIEW_REQUIRED"
                gh.prs[1]?.latestReviewStates = ["DISMISSED"]
                await test.tick(train)
                #expect(test.state(train, 1) == .needsYou)
                gh.suite(1, .success)
                await test.tick(train)
                gh.prs[1]?.review = "APPROVED"
                gh.prs[1]?.latestReviewStates = ["APPROVED"]
            }
            gh.now += 60
            await update()
            gh.behind = [1: 1]
            await update()
            await test.tick(train)
            if !acting { gh.merge(1) }
            await test.tick(train)
            let one = test.compared(train)
            #expect(one?.outcome == .asPlanned && one?.plannedSuites == 2, "acting: \(acting)")
            // The one from before the train is in what happened.
            #expect(one?.suites == 3, "acting: \(acting)")
        }
    }

    /// Somebody else's `ci:full` on a PR the train wouldn't test yet.
    @Test func aSuiteNobodyPlannedIsNotCounted() async {
        add(1, review: "REVIEW_REQUIRED")
        gh.label(1, .running)
        let train = train(acting: false)
        await tick(train)
        gh.push(1)
        await tick(train)
        #expect(!planned(train, 1).contains(.suite))
    }

    @Test func aPRThatLeavesAndComesBackHasEachSuiteCountedOnce() async throws {
        add(1)
        gh.label(1, .running)
        let train = train(acting: false)
        await tick(train)
        let id = try #require(box.sessions[1])
        for _ in 0..<2 {
            box.settings[id] = .ask
            await tick(train)
            #expect(compared(train)?.outcome == .left)
            box.settings[id] = .ship
            await tick(train)
            #expect(compared(train)?.outcome == .open)
        }
        gh.suite(1, .success)
        await tick(train)
        gh.merge(1)
        await tick(train)
        let one = compared(train)
        #expect(one?.outcome == .asPlanned && one?.plannedSuites == 1 && one?.suites == 1)
    }

    @Test func unknownKeepsTheStateWithoutATurnToo() async {
        for strict in [true, false] {
            let test = MergeTrainTests()
            test.gh.strict = strict
            test.add(1)
            test.add(2)
            test.gh.label(1, .running)
            let train = test.train(acting: false)
            await test.tick(train)
            let before = [test.state(train, 1), test.state(train, 2)]
            #expect(before == [.testing, strict ? .ready : .testing])
            for n in [1, 2] { test.gh.prs[n]?.mergeable = "UNKNOWN" }
            await test.tick(train)
            #expect([test.state(train, 1), test.state(train, 2)] == before)
        }
    }

    /// Everything the daemon's train can run, for a PR that is due an update,
    /// one that is due `ci:full` and one that is due a merge.
    @Test func theLiveTrainOnlyReadsFromGitHubWhereItDoesNotAct() async throws {
        final class Recorder: ShellRunner, @unchecked Sendable {
            let lock = NSLock()
            var calls: [[String]] = []
            func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
                lock.withLock { calls.append(args) }
                if args.contains(where: { $0.contains("/compare/") }) {
                    return #"{"behind_by":\#(args.contains { $0.hasSuffix("h1") } ? 1 : 0)}"#
                }
                if args.starts(with: ["gh", "pr", "list"]) { return "[]" }
                if let n = args.first(where: { $0.hasPrefix("number=") }).flatMap({ Int($0.dropFirst(7)) }) {
                    return CIQueuePolicyTests.graphQL(
                        n, mss: n == 3 ? "CLEAN" : "BLOCKED", labels: ["crow:merge"] + (n == 3 ? ["ci:full"] : []),
                        timeline: n == 3 ? [.on("2026-10-23T09:00:00Z")] : [],
                        suites: [.init(
                            created: "2026-10-23T09:01:00Z",
                            runs: n == 3 ? CIQueuePolicyTests.green : CIQueuePolicyTests.failClosed,
                            conclusion: n == 3 ? "SUCCESS" : "FAILURE")],
                        latestReviews: [["state": "APPROVED", "commit": ["oid": "h\(n)"]]],
                        rollupState: n == 3 ? "SUCCESS" : "FAILURE")
                }
                return #"{"data":{"repository":{"ref":null}}}"#
            }
        }
        let shell = Recorder()
        for (n, due) in [(1, MergeTrainLog.Row.Kind.update), (2, .addLabel), (3, .merge)] {
            let test = MergeTrainTests()
            test.add(n)
            let train = MergeTrain(
                appState: test.appState, directory: test.directory, shell: shell, enabledProvider: { true })
            train.mergeSettingProvider = { _ in .ship }
            train.mergeGateRulesProvider = { _, _ in .approvedOnly }
            await train.tick()
            #expect(train.log.rows.contains { $0.kind == due }, "PR \(n) wasn't due \(due)")
        }
        #expect(!shell.calls.isEmpty)
        for args in shell.calls {
            let read = args.starts(with: ["gh", "pr", "list"])
                || args.starts(with: ["gh", "api", "graphql"]) && !args.contains { $0.contains("mutation") }
                || args.count == 3 && args.starts(with: ["gh", "api"]) && args[2].contains("/compare/")
            #expect(read, "not a read: \(args)")
        }
    }

    @Test func aLowRateLimitIsLeftToTheOthers() async {
        add(1)
        appState.githubRateLimit = GitHubRateLimit(remaining: 10, limit: 5_000, resetAt: gh.now + 3_600, cost: 1, observedAt: gh.now)
        let train = train(acting: false)
        await tick(train)
        #expect(gh.reads == 0)
    }

    // MARK: What it shows

    @Test func eachCarSaysItsPlaceAndWhy() async throws {
        for n in 1...3 { add(n) }
        add(4, review: "REVIEW_REQUIRED")
        gh.label(1, .running)
        let train = train(acting: false)
        await tick(train)
        let places = (1...4).map { train.place(repo: "O/R", number: $0) }
        #expect(places.map { $0?.train?.place } == [1, 2, 3, 4])
        #expect(places.map { $0?.train?.of } == [4, 4, 4, 4])
        #expect(places.map { $0?.reasons } == [
            ["its full suite is running"], ["1 PR ahead of it"], ["2 PRs ahead of it"], ["not approved yet"],
        ])
        #expect(places[0]?.train?.state == .testing && places[0]?.train?.shadow == true)
        #expect(train.place(repo: "o/r", number: 9) == nil)

        var config = AppConfig()
        config.experiments[ExperimentSpec.ciFullChip.key] = ExperimentState(enabled: true)
        let id = try #require(box.sessions[1])
        appState.prStatus[id] = PRStatus(checksPass: .pending, usesCIGate: true, fullSuite: .running)
        func chip() -> JSONValue? {
            CIFullChipSource(appState: appState, config: config, queue: nil, train: train)?.snapshot(for: id)?.json
                .objectValue?["queue"]?.objectValue?["train"]
        }
        #expect(chip() == .object([
            "place": .int(1), "of": .int(4), "state": .string("testing"), "stop": .null, "shadow": .bool(true)]))
        // The CI queue is what adds the label while it is on.
        config.ciQueue.enabled = true
        #expect(chip() == nil)
    }

    /// A repo whose last PR merged is when someone looks at how it went.
    @Test func aFinishedRepoStaysForAWeek() async {
        add(1)
        gh.label(1, .success)
        var train = train(acting: false)
        await tick(train)
        gh.merge(1)
        await tick(train)
        func merged() -> Int? { train.statusJSON().arrayRepo?["merged"]?.arrayValue?.count }
        #expect(cars(train).isEmpty && merged() == 1)
        train.log.flush()
        train = self.train(acting: false)
        // The merge completes its session.
        appState.sessions[0].status = .completed
        let reads = gh.reads
        await tick(train)
        #expect(merged() == 1 && gh.reads == reads, "it costs no reads")
        await tick(train, after: 2 * 86_400)
        #expect(merged() == 0, "not today's, but the repo and its comparison are still there")
        await tick(train, after: MergeTrain.shownFor)
        #expect(merged() == nil)
    }

    // MARK: The log

    @Test func theLogOutlivesARestartForTwoWeeksAndSkipsADamagedLine() throws {
        let start = gh.now
        let log = MergeTrainLog(directory: directory, now: start)
        log.append(.init(at: start, repo: "o/r", pr: 1, side: .planned, kind: .update, head: "h", detail: "why"))
        log.append(.init(at: start + 86_400, repo: "o/r", pr: 1, side: .happened, kind: .merged))
        log.flush()
        #expect(MergeTrainLog(directory: directory, now: start).rows == log.rows)

        let file = directory.appendingPathComponent(MergeTrainLog.fileName)
        try (Data("{half a li\n".utf8) + Data(contentsOf: file)).write(to: file)
        let later = MergeTrainLog(directory: directory, now: start + MergeTrainLog.keptFor + 60)
        #expect(later.rows.map(\.kind) == [.merged])
        later.flush()
        #expect(try String(contentsOf: file, encoding: .utf8).split(separator: "\n").count == 1)
    }

    @Test func aStateFileThatCannotBeReadStartsAfresh() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("nonsense".utf8).write(to: directory.appendingPathComponent(MergeTrain.stateFileName))
        add(1)
        let train = train(acting: true)
        await tick(train)
        #expect(gh.writes == ["label 1"])
    }
}

/// The plan beside what happened.
@Suite("MergeTrain comparison (crow#1978)")
struct MergeTrainComparisonTests {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    static func rows(_ pr: Int, repo: String = "o/r", _ steps: [(MergeTrainLog.Row.Side, MergeTrainLog.Row.Kind)])
        -> [MergeTrainLog.Row] {
        steps.enumerated().map {
            .init(at: start + Double($0.offset * 60), repo: repo, pr: pr, side: $0.element.0, kind: $0.element.1)
        }
    }

    @Test func aPRIsJudgedOnTheCommitThatMerged() {
        func outcome(_ steps: [(MergeTrainLog.Row.Kind, String)]) -> MergeTrainComparison.Outcome? {
            let rows = steps.map { kind, head in
                MergeTrainLog.Row(
                    at: Self.start, repo: "o/r", pr: 1, side: kind == .merged ? .happened : .planned, kind: kind,
                    head: head)
            }
            return MergeTrainComparison.all(rows, since: Self.start).first?.prs.first?.outcome
        }
        #expect(outcome([(.suite, "a"), (.merge, "a"), (.merged, "a")]) == .asPlanned)
        #expect(outcome([(.suite, "a"), (.merge, "a"), (.suite, "b"), (.merged, "b")]) == .early)
        #expect(outcome([(.suite, "a"), (.merge, "a"), (.merged, "b")]) == .outOfTurn)
    }

    @Test func aPRIsJudgedByWhatWasPlannedBeforeItMerged() throws {
        let log = Self.rows(1, [(.planned, .suite), (.happened, .suiteStarted), (.planned, .merge), (.happened, .merged)])
            + Self.rows(2, [(.planned, .suite), (.happened, .suiteStarted), (.happened, .suiteStarted), (.happened, .merged)])
            + Self.rows(3, [(.happened, .suiteStarted), (.happened, .merged)])
            + Self.rows(4, [(.planned, .suite), (.planned, .mergeRefused)])
            + Self.rows(5, [(.happened, .closed)]) + Self.rows(6, [(.happened, .left)])
            + Self.rows(7, repo: "o/other", [(.happened, .merged)])
        let all = MergeTrainComparison.all(log, since: Self.start)
        #expect(all.map(\.repo) == ["o/other", "o/r"])
        let one = try #require(MergeTrainComparison.all(log, repo: "o/r", since: Self.start).first)
        #expect(one.prs.map(\.outcome) == [.asPlanned, .early, .outOfTurn, .open, .closed, .left])
        #expect(one.compared.map(\.number) == [1, 2])
        #expect(one.plannedSuitesPerPR == 1 && one.suitesPerPR == 1.5)
        #expect(one.refusedMerges == 1)
        #expect(MergeTrainComparison.all(log, since: Self.start + 86_400).isEmpty)
    }
}

private extension JSONValue {
    /// The first repo of a status answer.
    var arrayRepo: [String: JSONValue]? {
        guard case .array(let repos)? = objectValue?["repos"] else { return nil }
        return repos.first?.objectValue
    }
}
