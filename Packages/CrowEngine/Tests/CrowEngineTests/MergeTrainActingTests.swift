import CrowCore
import CrowIPC
import CrowProvider
import Foundation
import Testing
@testable import CrowEngine

/// The merge train in charge of a repo (crow#1983): when it may write, what a
/// failed write does, and Merge PR. On `MergeTrainTests`' fake GitHub.
@Suite("MergeTrain, acting (crow#1983)")
@MainActor
struct MergeTrainActingTests {
    let t = MergeTrainTests()

    // MARK: On and off

    @Test func actingIsTurnedOnAndOffWithoutARestart() async {
        t.box.acting = []
        t.add(1)
        let train = t.train(acting: true)
        await t.tick(train)
        #expect(t.gh.writes.isEmpty && !train.acts(in: "o/r"))
        #expect(t.planned(train, 1).contains(.addLabel), "it only plans")
        t.box.acting = ["O/R"]
        await t.tick(train)
        #expect(t.gh.writes == ["label 1"] && train.acts(in: "O/r"))
        t.gh.suite(1, .success)
        t.box.acting = []
        await t.tick(train)
        #expect(t.gh.writes == ["label 1"], "back to planning, it doesn't merge")
    }

    @Test func itActsWithTheTrialOffAndPlansNowhereElse() async {
        t.add(1)
        let id = t.box.sessions[1]!
        t.appState.links[id]?.append(SessionLink(
            sessionID: id, label: "PR #9", url: "https://github.com/o/other/pull/9", linkType: .pr))
        let train = t.train(acting: true)
        train.enabledProvider = { false }
        await t.tick(train)
        #expect(t.gh.writes == ["label 1"])
        #expect(Array(train.repos.keys) == ["o/r"])
        #expect(train.statusJSON().objectValue?["shadow"] == .bool(false))
    }

    /// The operator can turn it off while a pass reads GitHub. The step that
    /// was due is then planned and not taken.
    @Test func turnedOffDuringAPassItWritesNothingMore() async {
        t.add(1)
        let box = t.box
        t.gh.onRead = { _ in box.acting = [] }
        let train = t.train(acting: true)
        await t.tick(train)
        #expect(t.gh.writes.isEmpty)
    }

    /// The same for the PR's setting: one that leaves Ship isn't merged by a
    /// pass that began before.
    @Test func aPRThatLeavesShipDuringAPassIsNotMerged() async {
        t.add(1)
        t.gh.label(1, .success)
        let (box, id) = (t.box, t.box.sessions[1]!)
        t.gh.onRead = { _ in box.settings[id] = .hold }
        await t.tick(t.train(acting: true))
        #expect(!t.gh.writes.contains("merge 1"))
    }

    /// The auto-merge watcher merges the Ship PRs of these too, and leaves
    /// them to the train where it acts. So the train must take them, or
    /// nothing would (crow#1983).
    @Test(arguments: ["snoozed", "completed", "job", "another branch"])
    func everyShipPRTheWatcherWouldMergeIsOnIt(which: String) async {
        t.add(1)
        t.appState.prStatus[t.box.sessions[1]!] = PRStatus(checksPass: .unknown, reviewStatus: .approved, isOpen: true)
        switch which {
        case "snoozed": t.appState.sessions[0].status = .paused
        case "completed": t.appState.sessions[0].status = .completed
        case "job": t.appState.sessions[0].kind = .job
        default: t.gh.prs[1]?.headRef = "someone-elses"
        }
        let train = t.train(acting: true)
        await t.tick(train)
        #expect(t.gh.writes == ["label 1"])
        // Where it only plans, the plan stays with the live sessions' own PRs.
        t.box.acting = []
        await t.tick(train)
        #expect(t.cars(train).isEmpty)
    }

    /// A PR that a Manager links too is on it for the work session, wherever
    /// the Manager is in the list (crow#2089).
    @Test func aPRSharedWithAManagerMergesForTheWorkSession() async {
        t.add(1)
        let work = t.box.sessions[1]!
        t.appState.sessions[0].status = .completed
        let manager = Session(name: "Manager 2", kind: .manager)
        t.appState.sessions.insert(manager, at: 0)
        t.appState.links[manager.id] = t.appState.links(for: work)
        for id in [manager.id, work] {
            t.box.settings[id] = .ship
            t.appState.prStatus[id] = PRStatus(checksPass: .unknown, reviewStatus: .approved, isOpen: true)
        }
        t.gh.label(1, .success)
        let train = t.train(acting: true)
        var merged: [UUID] = []
        train.onMerged = { id, _, _ in merged.append(id) }
        await t.tick(train)
        #expect(t.gh.writes == ["merge 1"])
        #expect(merged == [work])
    }

    /// A finished session's merged PR isn't read again on every tick.
    @Test func aFinishedSessionsMergedPRIsNotRead() async {
        t.add(1)
        t.appState.sessions[0].status = .completed
        t.appState.prStatus[t.box.sessions[1]!] = PRStatus(
            checksPass: .passing, reviewStatus: .approved, mergeable: .merged, isOpen: false)
        var reads = 0
        t.gh.onRead = { _ in reads += 1 }
        await t.tick(t.train(acting: true))
        #expect(reads == 0)
    }

    /// A review session's PR is merged by the session that wrote it.
    @Test func aReviewSessionsPRIsNotOnIt() async {
        t.add(1)
        t.appState.sessions[0].kind = .review
        let train = t.train(acting: true)
        await t.tick(train)
        #expect(t.cars(train).isEmpty && t.gh.writes.isEmpty)
    }

    @Test func aPRThatCannotBeReadSaysSo() async {
        t.add(1)
        t.gh.prs[1] = nil
        let train = t.train(acting: true)
        await t.tick(train)
        #expect(train.waitingFor(repo: "O/R", number: 1).contains("HTTP 502"))
    }

    // MARK: Failures

    @Test(arguments: [
        "HTTP 502: Bad Gateway", "error connecting to api.github.com", "API rate limit exceeded for user",
        "GraphQL: Base branch was modified. Review and try the merge again.",
        "Pull request is not mergeable: the base branch policy prohibits the merge.",
    ])
    func aPassingFailureIsRetriedAndNeverGivenUpOn(error: String) async {
        t.add(1)
        t.gh.label(1, .success)
        t.gh.failing = "merge"
        t.gh.error = error
        let train = t.train(acting: true)
        await t.tick(train)
        await t.tick(train, after: 15)
        #expect(t.gh.writes == ["merge 1"], "not again within a minute")
        #expect(t.cars(train).first?.need.reasons.last?.contains("Crow tries again") == true)
        for _ in 0..<8 { await t.tick(train) }
        #expect(t.gh.writes.count == 9)
        #expect(train.block(repo: "o/r", number: 1) == nil)
        t.gh.failing = nil
        await t.tick(train)
        #expect(t.gh.prs[1]?.state == "MERGED")
    }

    @Test func aFailureThatDoesNotPassIsGivenUpOnAndRetryTriesAgain() async {
        t.add(1)
        t.gh.label(1, .success)
        t.gh.failing = "merge"
        let train = t.train(acting: true)
        for _ in 0..<8 { await t.tick(train) }
        #expect(t.gh.writes.count == train.timing.attempts)
        guard case .failed(let why)? = train.block(repo: "O/R", number: 1) else { return #expect(Bool(false)) }
        #expect(why.contains("HTTP 403"))
        t.gh.failing = nil
        #expect(train.retry(repo: "O/R", number: 1))
        #expect(!train.retry(repo: "o/r", number: 1), "nothing left to forget")
        await t.tick(train)
        #expect(t.gh.prs[1]?.state == "MERGED")
    }

    /// The loop comes by every 15 seconds while a step is due. A short outage
    /// nobody recognizes must not use up the tries before it is over.
    @Test(arguments: ["update", "label", "merge", "unlabel"])
    func triesAreAMinuteApartAtTheLoopsOwnPace(step: String) async {
        t.add(1)
        t.add(2)
        switch step {
        case "update": t.gh.behind[1] = 1
        case "merge": t.gh.label(1, .success)
        case "unlabel": for n in 1...2 { t.gh.label(n, .running) }
        default: break
        }
        let write = step == "unlabel" ? "unlabel 2" : "\(step) 1"
        t.gh.failing = step
        let train = t.train(acting: true)
        await t.tick(train)
        var tried = [t.gh.now]
        #expect(t.gh.writes == [write])
        for _ in 0..<40 {
            let before = t.gh.writes.filter { $0 == write }.count
            await t.tick(train, after: train.nextInterval)
            if t.gh.writes.filter({ $0 == write }).count > before { tried.append(t.gh.now) }
        }
        #expect(tried.count == train.timing.attempts)
        #expect(zip(tried, tried.dropFirst()).allSatisfy { $1.timeIntervalSince($0) >= 60 })
    }

    /// With nothing to do but wait, it reads GitHub once a minute again.
    @Test(arguments: ["update", "label", "merge"], ["HTTP 403: Must have admin rights", "HTTP 502: Bad Gateway"])
    func aStepThatFailedIsNoReasonToHurry(step: String, error: String) async {
        t.add(1)
        if step == "update" { t.gh.behind[1] = 1 }
        if step == "merge" { t.gh.label(1, .success) }
        let train = t.train(acting: true)
        t.gh.failing = step
        t.gh.error = error
        await t.tick(train)
        #expect(train.nextInterval == MergeTrain.fastInterval, "it was about to take the step")
        for _ in 0..<20 where train.nextInterval == MergeTrain.fastInterval { await t.tick(train, after: 15) }
        for _ in 0..<5 {
            #expect(train.nextInterval == MergeTrain.interval)
            await t.tick(train, after: train.nextInterval)
        }
        // Back to work, it hurries again.
        t.gh.failing = nil
        _ = train.retry(repo: "o/r", number: 1)
        t.gh.now += 60
        await train.tick()
        #expect(train.nextInterval == MergeTrain.fastInterval)
        #expect(t.gh.writes.suffix(2) == ["\(step) 1", "\(step) 1"])
    }

    // MARK: Restarts

    /// `prStatus` is empty until the first board poll after a restart. The PR
    /// of a session only that map vouches for keeps its turn and its suite.
    @Test(arguments: ["completed", "job", "held"])
    func aRestartGoesOnWhereItWas(which: String) async {
        t.add(1)
        t.add(2)
        let status = PRStatus(checksPass: .unknown, reviewStatus: .approved, isOpen: true)
        t.appState.prStatus[t.box.sessions[1]!] = status
        switch which {
        case "completed": t.appState.sessions[0].status = .completed
        case "job": t.appState.sessions[0].kind = .job
        default: t.appState.sessions[0].status = .paused
        }
        await t.tick(t.train(acting: true))
        t.gh.suite(1, .running)
        #expect(t.gh.writes == ["label 1"])

        t.appState.prStatus = [:]
        let second = t.train(acting: true)
        for _ in 0..<2 { await t.tick(second) }
        #expect(t.cars(second).first { $0.hasTurn }?.pr.number == 1)
        t.appState.prStatus[t.box.sessions[1]!] = status
        await t.tick(second)
        #expect(t.gh.writes == ["label 1"])
        t.gh.suite(1, .success)
        for _ in 0..<2 { await t.tick(second) }
        #expect(t.gh.writes == ["label 1", "merge 1", "update 2"])
    }

    /// One that merged while crowd was down is read once, and one the train
    /// never had isn't read before the poll says it is open.
    @Test func aRestartReadsNoFinishedPRTwice() async {
        for n in 1...3 { t.add(n) }
        for n in 0..<2 { t.appState.sessions[n].status = .completed }
        t.appState.prStatus[t.box.sessions[1]!] = PRStatus(
            checksPass: .unknown, reviewStatus: .approved, isOpen: true)
        await t.tick(t.train(acting: true))
        t.gh.merge(1)
        t.appState.prStatus = [:]
        var reads: [Int] = []
        t.gh.onRead = { reads.append($0) }
        let second = t.train(acting: true)
        for _ in 0..<3 { await t.tick(second) }
        #expect(reads.filter { $0 == 1 }.count == 1)
        #expect(!reads.contains(2))
        #expect(second.memory(of: "o/r")?.merges[1] != nil)
        #expect(t.cars(second).map(\.pr.number) == [3])
    }

    // MARK: Whose PR it is

    /// The train won't test such a PR, so a person labels it on GitHub. It
    /// leaves that label on, and waits for that suite as for any other.
    @Test func aLabelAPersonPutsOnAPRNoSessionHereWroteStays() async {
        for n in 1...3 { t.add(n) }
        let train = t.train(acting: true)
        train.crowAuthoredProvider = { pr, _ in .success(pr.number != 1) }
        for _ in 0..<3 { await t.tick(train) }
        #expect(t.gh.writes == ["label 2"])
        t.gh.label(1, .running)
        t.gh.label(3, .running)
        for _ in 0..<3 { await t.tick(train) }
        #expect(t.gh.writes == ["label 2", "unlabel 3"], "only its own, out of turn")
        #expect(t.gh.prs[1]?.labelConfirmed == true)
        t.gh.suite(2, .success)
        for _ in 0..<3 { await t.tick(train) }
        #expect(t.gh.writes == ["label 2", "unlabel 3", "merge 2"], "3 waits for the suite on 1")
        t.gh.merge(1)
        for _ in 0..<2 { await t.tick(train) }
        #expect(Array(t.gh.writes.dropFirst(3)) == ["update 3", "label 3"])
    }

    /// Labeled before the train ever looked at it, it gets no turn either.
    @Test func aRunningSuiteDoesNotMakeSuchAPRTheFront() async {
        t.add(1)
        t.add(2)
        t.gh.label(1, .running)
        let train = t.train(acting: true)
        train.crowAuthoredProvider = { pr, _ in .success(pr.number != 1) }
        for _ in 0..<2 { await t.tick(train) }
        #expect(t.cars(train).first { $0.hasTurn }?.pr.number == 2)
        #expect(t.gh.writes.isEmpty)
    }

    /// While GitHub can't say whose it is, the label stays.
    @Test func aLabelStaysWhileTheCommitsCannotBeRead() async {
        t.add(1)
        t.add(2)
        let train = t.train(acting: true)
        await t.tick(train)
        t.gh.label(2, .running)
        var answer: Result<Bool, CIQueueIOError> = .failure(CIQueueIOError("HTTP 502"))
        train.crowAuthoredProvider = { _, _ in answer }
        for _ in 0..<5 { await t.tick(train) }
        #expect(t.gh.writes == ["label 1"])
        answer = .success(true)
        await t.tick(train)
        #expect(t.gh.writes == ["label 1", "unlabel 2"])
    }

    @Test func aPRNoSessionHereWroteIsLeftAloneAndTheNextGoes() async {
        t.add(1)
        t.add(2)
        let train = t.train(acting: true)
        var asked: [Int] = []
        train.crowAuthoredProvider = { pr, _ in
            asked.append(pr.number)
            return .success(pr.number != 1)
        }
        for _ in 0..<3 { await t.tick(train) }
        #expect(!t.gh.writes.contains { $0.hasSuffix(" 1") })
        #expect(t.gh.writes == ["label 2"])
        #expect(asked == [1, 2], "once per head")
        #expect(train.block(repo: "o/r", number: 1) == .notOurs)
        // Merge PR is the operator's own word for it.
        train.putFirst(repo: "o/r", number: 1, sessionID: t.box.sessions[1]!)
        t.gh.suite(2, .success)
        for _ in 0..<3 { await t.tick(train) }
        #expect(t.gh.writes.contains("update 1") && train.block(repo: "o/r", number: 1) == nil)
    }

    @Test func commitsThatCannotBeReadStopTheStepUntilTheyCan() async {
        t.add(1)
        let train = t.train(acting: true)
        var answer: Result<Bool, CIQueueIOError> = .failure(CIQueueIOError("HTTP 502"))
        train.crowAuthoredProvider = { _, _ in answer }
        for _ in 0..<5 { await t.tick(train) }
        #expect(t.gh.writes.isEmpty)
        answer = .success(true)
        await t.tick(train)
        #expect(t.gh.writes == ["label 1"])
    }

    // MARK: Merge PR

    @Test func mergePRGoesToTheFront() async {
        for n in 1...3 { t.add(n) }
        let train = t.train(acting: true)
        #expect(train.putFirst(repo: "O/R", number: 3, sessionID: t.box.sessions[3]!) == nil)
        await t.tick(train)
        #expect(t.gh.writes == ["label 3"])
        #expect(t.cars(train).map(\.pr.number) == [3, 1, 2])
    }

    @Test func mergePRWaitsForASuiteThatIsPaidForAndNotForOneThatIsNot() async {
        for n in 1...3 { t.add(n) }
        let train = t.train(acting: true)
        await t.tick(train)
        t.gh.suite(1, .running)
        #expect(train.putFirst(repo: "o/r", number: 3, sessionID: t.box.sessions[3]!) == nil,
                "as of the last pass no suite had started")
        await t.tick(train)
        #expect(train.putFirst(repo: "o/r", number: 3, sessionID: t.box.sessions[3]!) == 1)
        #expect(t.gh.writes == ["label 1"])
        t.gh.suite(1, .success)
        for _ in 0..<2 { await t.tick(train) }
        #expect(t.gh.writes == ["label 1", "merge 1", "update 3"])
    }

    /// The click survives a restart, and is not needed again after the merge.
    @Test func aClickSurvivesARestart() async {
        t.add(1)
        t.add(2)
        let first = t.train(acting: true)
        first.putFirst(repo: "o/r", number: 2, sessionID: t.box.sessions[2]!)
        let second = t.train(acting: true)
        await t.tick(second)
        #expect(t.gh.writes == ["label 2"])
        t.gh.suite(2, .success)
        for _ in 0..<2 { await t.tick(second) }
        #expect(t.gh.prs[2]?.state == "MERGED")
        #expect(second.memory(of: "o/r")?.asked?.isEmpty != false)
    }

    /// `crow:merge` may not be on the PR yet; the click is the ask.
    @Test func aClickedPRNeedsNoMergeLabel() async {
        t.add(1)
        t.gh.prs[1]?.labels = []
        t.gh.label(1, .success)
        let train = t.train(acting: true)
        train.putFirst(repo: "o/r", number: 1, sessionID: t.box.sessions[1]!)
        var merged: [Bool] = []
        train.onMerged = { _, _, asked in merged.append(asked) }
        await t.tick(train)
        #expect(t.gh.prs[1]?.state == "MERGED" && merged == [true])
    }

    /// PR #2049 review: a click on a review session doesn't make the PR Ship,
    /// so it was judged on GitHub's review decision alone, which a repo that
    /// doesn't dismiss stale approvals keeps through later pushes.
    @Test(arguments: [SessionKind.review, .work])
    func aCommitPushedAfterTheClickNeedsItsOwnApproval(kind: SessionKind) async {
        t.add(1, kind == .review ? nil : .ship)
        t.appState.sessions[0].kind = kind
        t.gh.prs[1]?.approvedCommitOids = ["h1"]
        let train = t.train(acting: true)
        train.putFirst(repo: "o/r", number: 1, sessionID: t.box.sessions[1]!)
        await t.tick(train)
        #expect(t.gh.writes == ["label 1"])
        t.gh.push(1)
        t.gh.suite(1, .success)
        for _ in 0..<3 { await t.tick(train) }
        #expect(t.gh.writes == ["label 1"], "h1+ is approved by nobody")
        #expect(t.cars(train).first?.need.stop == .staleApproval)
        t.gh.prs[1]?.approvedCommitOids = ["h1+"]
        await t.tick(train)
        #expect(t.gh.writes == ["label 1", "merge 1"])
    }

    /// The approval can go stale between the pass and its merge.
    @Test func aStaleApprovalOnTheReadBeforeTheMergeStopsAClickedPR() async {
        t.add(1, nil)
        t.appState.sessions[0].kind = .review
        t.gh.prs[1]?.approvedCommitOids = ["h1"]
        t.gh.label(1, .success)
        let train = t.train(acting: true)
        train.putFirst(repo: "o/r", number: 1, sessionID: t.box.sessions[1]!)
        var reads = 0
        let gh = t.gh
        gh.onRead = { _ in
            reads += 1
            if reads == 2 { gh.prs[1]?.approvedCommitOids = ["h0"] }
        }
        await t.tick(train)
        #expect(reads == 2 && gh.writes.isEmpty)
    }

    /// The click waives the trailer. Where the repo merges without a review,
    /// that left nothing to vouch for commits pushed after it.
    @Test(arguments: [Result<Bool, CIQueueIOError>.success(true), .success(false), .failure(CIQueueIOError("HTTP 502"))])
    func whereNoReviewIsNeededAClickedPROfNobodyHereNeedsAnApproval(authored: Result<Bool, CIQueueIOError>) async {
        t.add(1, nil, review: "")
        t.appState.sessions[0].kind = .review
        t.gh.label(1, .success)
        let train = t.train(acting: true)
        train.mergeGateRulesProvider = { _, _ in MergeGateRules(mergeWithoutReview: true) }
        train.crowAuthoredProvider = { _, _ in authored }
        train.putFirst(repo: "o/r", number: 1, sessionID: t.box.sessions[1]!)
        await t.tick(train)
        #expect(t.gh.writes == (authored == .success(true) ? ["merge 1"] : []))
        t.gh.prs[1]?.review = "APPROVED"
        await t.tick(train)
        #expect(t.gh.prs[1]?.state == "MERGED")
    }

    /// Hold or Ask me after the click, a deleted session, or a repo that goes
    /// back to planning: the click is over, also once Ship is back.
    @Test(arguments: ["hold", "ask", "deleted", "not acting"])
    func aClickEnds(how: String) async {
        t.add(1)
        t.add(2)
        let train = t.train(acting: true)
        let id = t.box.sessions[2]!
        train.putFirst(repo: "o/r", number: 2, sessionID: id)
        switch how {
        case "hold": t.box.settings[id] = .hold
        case "ask": t.box.settings[id] = .ask
        case "deleted": t.appState.sessions.removeAll { $0.id == id }
        default: t.box.acting = []
        }
        await t.tick(train)
        #expect(!t.gh.writes.contains("label 2"))
        t.box.settings[id] = .ship
        t.box.acting = ["o/r"]
        await t.tick(train)
        #expect(!t.gh.writes.contains("label 2") && train.memory(of: "o/r")?.asked == nil)
    }

    /// A pass holds its repo's memory across its reads and writes it back at
    /// the end, so a click during it must not be lost.
    @Test func aClickDuringAPassIsKept() async {
        t.add(1)
        t.add(2)
        let train = t.train(acting: true)
        let id = t.box.sessions[2]!
        var clicked = false
        train.crowAuthoredProvider = { _, _ in
            if !clicked {
                clicked = true
                train.putFirst(repo: "o/r", number: 2, sessionID: id)
            }
            return .success(true)
        }
        await t.tick(train)
        #expect(clicked && train.memory(of: "o/r")?.asked?.map(\.pr) == [2])
    }

    /// A tick asked for during a pass runs right after it, not beside it.
    @Test func aTickDuringAPassRunsAfterIt() async {
        t.add(1)
        let train = t.train(acting: true)
        var ticks = 0
        train.crowAuthoredProvider = { _, _ in
            ticks += 1
            await train.tick()
            return .success(true)
        }
        await t.tick(train)
        #expect(ticks == 1 && t.gh.writes == ["label 1"])
    }

    // MARK: Files and gh

    /// `merge-train.json` as the last release wrote it has no clicks and no
    /// `passing`.
    @Test func aStateFileFromTheLastReleaseIsRead() async throws {
        t.add(1)
        t.add(2)
        try FileManager.default.createDirectory(at: t.directory, withIntermediateDirectories: true)
        try Data(#"""
        {"o/r":{"turn":{"pr":2,"since":0,"state":"ready"},"seen":{},"steps":{"add_ci_full:2:h2":{"plannedAt":0,"tries":0}},
         "logged":[],"gatedWorkflows":["Test"],"merges":{},"labelIsOurs":[],"passedOver":{"1":"x"}}}
        """#.utf8).write(to: t.directory.appendingPathComponent(MergeTrain.stateFileName))
        await t.tick(t.train(acting: true))
        #expect(t.gh.writes == ["label 2"], "the turn it saved goes on")
    }

    @Test func takingALabelOffIsOnlyForAnActingRepo() async {
        t.add(1, .hold)
        t.gh.label(1, .running)
        let train = t.train(acting: true)
        #expect(await train.takeLabelOff(repo: "O/R", number: 1) == nil)
        #expect(t.gh.writes == ["unlabel 1"])
        t.box.acting = []
        #expect(await train.takeLabelOff(repo: "o/r", number: 1) != nil)
        #expect(t.gh.writes == ["unlabel 1"])
    }

    final class Gh: ShellRunner, @unchecked Sendable {
        var calls: [[String]] = []
        var error: String?
        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            calls.append(args)
            if let error { throw ShellRunnerError.nonZeroExit(exitCode: 1, output: error) }
            return ""
        }
    }

    @Test func theLiveWritesAreTheOnesTheWatchersMake() async {
        let gh = Gh()
        let writes = MergeTrain.Actuator.live(shell: gh)
        let url = "https://github.com/o/r/pull/7"
        #expect(await writes.updateBranch("o/r", 7) == nil)
        #expect(await writes.removeLabel("o/r", 7) == nil)
        #expect(await writes.addLabel("o/r", 7) == nil)
        #expect(await writes.merge("o/r", 7, "abc1234def5678abc1234def5678abc1234def56") == nil)
        #expect(gh.calls.contains(["gh", "pr", "update-branch", url]))
        #expect(gh.calls.contains { $0.contains("--remove-label") && $0.contains("ci:full") && $0.contains(url) })
        #expect(gh.calls.contains { $0.contains("--add-label") && $0.contains("ci:full") && $0.contains(url) })
        #expect(gh.calls.last == [
            "gh", "pr", "merge", url, "--squash", "--delete-branch", "--match-head-commit",
            "abc1234def5678abc1234def5678abc1234def56",
        ])
        let before = gh.calls.count
        #expect(await writes.merge("--repo=x", 7, "abc1234def5678abc1234def5678abc1234def56") != nil)
        #expect(gh.calls.count == before, "a repo that isn't owner/name never reaches gh")
        gh.error = "HTTP 502: Bad Gateway"
        #expect(await writes.updateBranch("o/r", 7)?.message.contains("HTTP 502") == true)
    }

    // MARK: Settings

    @Test func theSettingIsReadLeniently() throws {
        func decode(_ json: String) throws -> MergeTrainSettings {
            try JSONDecoder().decode(MergeTrainSettings.self, from: Data(json.utf8))
        }
        #expect(try decode("{}").actingRepos.isEmpty)
        #expect(try decode(#"{"actingRepos":"o/r"}"#).actingRepos.isEmpty, "damaged acts nowhere")
        #expect(try decode(#"{"actingRepos":["B/b","a/A","b/B"]}"#).actingRepos == ["a/a", "b/b"])
        var settings = MergeTrainSettings()
        settings.setActs(true, in: "O/R")
        settings.setActs(true, in: "o/r")
        #expect(settings.acts(in: "o/R") && settings.actingRepos == ["o/r"])
        settings.setActs(false, in: "O/r")
        #expect(settings == MergeTrainSettings())
        // It must not take the rest of config.json with it.
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"mergeTrain":7}"#.utf8))
        #expect(config.mergeTrain.actingRepos.isEmpty)
    }

    @Test func passingFailuresAreToldFromTheOthers() {
        for passing in ["HTTP 503", "http 429: slow down", "dial tcp: connection refused", "unexpected EOF",
                        "GraphQL: Head branch was modified.", "Something went wrong while executing your query"] {
            #expect(AutoMergeController.isPassingFailure(passing), "\(passing)")
        }
        for lasting in ["HTTP 403: Resource not accessible", "HTTP 404", "HTTP 500123", "could not add label: 'ci:full' not found", ""] {
            #expect(!AutoMergeController.isPassingFailure(lasting), "\(lasting)")
        }
    }
}
