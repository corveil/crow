import Foundation
import Testing
import CrowCore
import CrowProvider
@testable import CrowEngine

/// crow#1977: a PR's setting is in force on GitHub, or its session says it
/// isn't, whatever fails on the way and however Crow found the PR.
@Suite("The merge setting is in force, or says it isn't (crow#1977)")
@MainActor
struct MergeSettingInForceTests {
    typealias Base = SessionAutonomyEngineTests
    typealias GitHub = SessionAutonomyEngineTests.ScriptedGitHub

    /// Poll until crowd has failed as often as it does before it slows down.
    private func failToTheCap(_ h: Base.Harness, _ pr: PRRecord) async throws {
        for attempt in 1...AutoMergeController.maxLabelWriteFailures {
            h.tracker.autoMerge.applyAutoMerge(viewerPRs: [pr])
            try await Base.waitFor { h.tracker.autoMerge.labelWriteFailures[Base.prURL]?.count == attempt }
        }
    }

    // MARK: - A label that can't be written

    @Test func aShipPRRecoversFromAnOutageByItself() async throws {
        let h = Base.harness(setting: .ship, shell: GitHub(latestReviewStates: ["APPROVED"], failing: ["--add-label"]))
        h.shell.crowSession = h.session.id
        let start = Date()
        h.tracker.mergeIO.now = { start }
        let unlabeled = Base.pr(labeled: false, reviewDecision: "APPROVED")
        try await failToTheCap(h, unlabeled)

        // The session says so, and goes on saying so on the next polls.
        for _ in 0..<2 {
            let state = try #require(h.state.autoMergeState[h.session.id])
            #expect(state.reason == "setting-not-applied")
            #expect(state.phase == .stalled)
            #expect(state.message.contains("set to Ship"))
            #expect(state.message.contains("couldn't add crow:merge"))
            #expect(state.message.contains("retry-auto-merge"))
            h.tracker.autoMerge.applyAutoMerge(viewerPRs: [unlabeled])
            await Base.settle()
        }
        #expect(h.calls(with: "--add-label").count == AutoMergeController.maxLabelWriteFailures)

        // GitHub is back. The next slow try gets through, and the PR merges.
        h.shell.failing = []
        h.tracker.mergeIO.now = { start + AutoMergeController.labelWriteRetryInterval + 1 }
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [unlabeled])
        try await Base.waitFor { h.shell.labels == ["crow:merge"] && h.tracker.autoMerge.labelWriteFailures.isEmpty }
        #expect(h.state.autoMergeState[h.session.id] == nil)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr(reviewDecision: "APPROVED")])
        try await Base.drain(h)
        #expect(h.calls(with: "--match-head-commit").count == 1)
    }

    @Test func aRetryTriesTheLabelAtOnceAndMerges() async throws {
        let h = Base.harness(setting: .ship, shell: GitHub(latestReviewStates: ["APPROVED"], failing: ["--add-label"]))
        h.shell.crowSession = h.session.id
        let unlabeled = Base.pr(labeled: false, reviewDecision: "APPROVED")
        h.tracker.autoMerge.targetedPRFetch = { _ in .init(prs: [unlabeled], complete: true, events: []) }
        try await failToTheCap(h, unlabeled)

        let failed = try await h.tracker.retryAutoMerge(sessionID: h.session.id)
        #expect(failed.warning?.contains("couldn't add crow:merge") == true)
        #expect(failed.current?.reason == "setting-not-applied")
        #expect(failed.cleared.isEmpty)

        h.shell.failing = []
        let result = try await h.tracker.retryAutoMerge(sessionID: h.session.id)
        #expect(result.cleared == ["setting-not-applied"])
        #expect(result.dispatch == "directMerge")
        #expect(result.warning == nil)
        try await Base.drain(h)
        #expect(h.calls(with: "--match-head-commit").count == 1)
    }

    /// With the watcher on or off: GitHub merges an armed PR by itself.
    @Test(arguments: [true, false])
    func aHoldPRThatStaysArmedSaysSoAndIsDisarmedLater(watcherOn: Bool) async throws {
        let h = Base.harness(setting: .hold, shell: GitHub(failing: ["--disable-auto"]), autoMergeEnabledAt: Date())
        h.tracker.autoMergeWatcherEnabledProvider = { watcherOn }
        let start = Date()
        h.tracker.mergeIO.now = { start }
        let pr = Base.pr(labeled: false)
        try await failToTheCap(h, pr)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [pr])
        let state = try #require(h.state.autoMergeState[h.session.id])
        #expect(state.message.contains("set to Hold"))
        #expect(state.message.contains("GitHub may still merge it"))

        h.shell.failing = []
        h.tracker.mergeIO.now = { start + AutoMergeController.labelWriteRetryInterval + 1 }
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [pr])
        try await Base.waitFor { h.state.sessions.first?.autoMergeEnabledAt == nil }
        try await Base.waitFor { h.state.autoMergeState[h.session.id] == nil }
    }

    // MARK: - Auto-merge an earlier Crow armed, turned off on GitHub since

    private static let cantDisable = "GraphQL: Can't disable auto-merge for this pull request (disablePullRequestAutoMerge)"

    /// `gh pr merge --disable-auto` fails when nothing is armed. That is what
    /// was wanted, so nothing is reported, and Ship merges the PR.
    @Test(arguments: [SessionAutonomy.ask, .hold])
    func anAlreadyDisarmedPRIsInLineAndCanShip(setting: SessionAutonomy) async throws {
        let h = Base.harness(
            setting: setting,
            shell: GitHub(latestReviewStates: ["APPROVED"], failing: ["--disable-auto"], failureOutput: Self.cantDisable),
            autoMergeEnabledAt: Date())
        h.shell.crowSession = h.session.id
        h.shell.autoMergeOff = true
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr(labeled: false, reviewDecision: "APPROVED")])
        try await Base.waitFor { h.state.sessions.first?.autoMergeEnabledAt == nil }
        try await Base.waitFor { h.tracker.autoMerge.labelWriteFailures.isEmpty }
        #expect(h.state.autoMergeState[h.session.id] == nil)
        #expect(h.stored == h.setting)

        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr(reviewDecision: "APPROVED")])
        try await Base.waitFor { h.calls(with: "--match-head-commit").count == 1 }
        try await Base.drain(h)
    }

    /// The same turned off while the PR is on Ship: Crow takes the merge over.
    @Test func aShipPRDisarmedOnGitHubIsMergedByCrow() async throws {
        let h = Base.harness(
            setting: .ship, shell: GitHub(latestReviewStates: ["APPROVED"]), autoMergeEnabledAt: Date())
        h.shell.crowSession = h.session.id
        let pr = Base.pr(reviewDecision: "APPROVED")

        // Still armed: GitHub merges it, and Crow stays out of the way.
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [pr])
        await Base.settle()
        #expect(h.state.sessions.first?.autoMergeEnabledAt != nil)
        #expect(h.state.autoMergeState[h.session.id]?.reason == "already-enabled")
        #expect(h.shell.writes.isEmpty)

        h.shell.autoMergeOff = true
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [pr])
        try await Base.waitFor { h.state.sessions.first?.autoMergeEnabledAt == nil }
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [pr])
        try await Base.waitFor { h.calls(with: "--match-head-commit").count == 1 }
        try await Base.drain(h)
        #expect(h.calls(with: "--disable-auto").isEmpty)

        // Crow's own merge sets the same field. While a poll still reads the
        // PR as open, that isn't an armed PR somebody turned off.
        #expect(h.state.sessions.first?.autoMergeEnabledAt != nil)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [pr])
        await Base.settle()
        #expect(h.state.sessions.first?.autoMergeEnabledAt != nil)
        #expect(h.calls(with: "--match-head-commit").count == 1)
    }

    @Test func aRetryNoticesItAtOnce() async throws {
        let h = Base.harness(
            setting: .ship, shell: GitHub(latestReviewStates: ["APPROVED"]), autoMergeEnabledAt: Date())
        h.shell.crowSession = h.session.id
        h.shell.autoMergeOff = true
        let pr = Base.pr(reviewDecision: "APPROVED")
        h.tracker.autoMerge.targetedPRFetch = { _ in .init(prs: [pr], complete: true, events: []) }
        let result = try await h.tracker.retryAutoMerge(sessionID: h.session.id)
        #expect(result.dispatch == "directMerge")
        try await Base.drain(h)
        #expect(h.calls(with: "--match-head-commit").count == 1)
    }

    // MARK: - A label that changed on GitHub since the last poll

    /// The setting chosen last wins, whatever the label said by then.
    @Test(arguments: [SessionAutonomy.hold, .ask, nil])
    func aSettingChosenAfterAnUnseenLabelWins(chosen: SessionAutonomy?) async throws {
        let h = Base.harness(setting: .ask, shell: GitHub(latestReviewStates: ["APPROVED"]))
        h.shell.crowSession = h.session.id
        let start = Date()
        h.tracker.mergeIO.now = { start }
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr(labeled: false, reviewDecision: "APPROVED")])
        _ = try await h.shell.run(args: ["gh", "pr", "edit", Base.prURL, "--add-label", "crow:merge"], env: [:], cwd: nil)

        #expect(try await h.tracker.setMergeSetting(sessionID: h.session.id, to: chosen).isEmpty)
        #expect(h.shell.labels.isEmpty)
        // A poll that read the PR before the write, then two after it settled.
        for (after, labeled) in [(30.0, true), (300, false), (500, false)] {
            h.tracker.mergeIO.now = { start + after }
            h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr(labeled: labeled, reviewDecision: "APPROVED")])
            await Base.settle()
            try await Base.drain(h)
        }
        #expect(h.setting?.mode == chosen ?? .ask)
        #expect(h.calls(with: "--match-head-commit").isEmpty)
    }

    /// The same when GitHub refuses the write: the next poll corrects the
    /// label and doesn't take it for a newer choice.
    @Test func aSettingChosenAfterAnUnseenLabelWinsWhenTheWriteFails() async throws {
        let h = Base.harness(setting: .ask, shell: GitHub(labels: ["crow:merge"], failing: ["--remove-label"]))
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr(labeled: false)])
        let warnings = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .hold)
        #expect(warnings.contains { $0.contains("take crow:merge off") })
        h.shell.failing = []
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr()])
        try await Base.waitFor { h.shell.labels.isEmpty }
        #expect(h.setting?.mode == .hold)
    }

    /// The other way: a label removed on GitHub, then Ship chosen.
    @Test func shipChosenAfterAnUnseenRemovalPutsTheLabelBack() async throws {
        let h = Base.harness(setting: .ship, shell: GitHub(labels: ["crow:merge"]))
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr()])
        _ = try await h.shell.run(args: ["gh", "pr", "edit", Base.prURL, "--remove-label", "crow:merge"], env: [:], cwd: nil)
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship)
        #expect(h.shell.labels == ["crow:merge"])
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr(labeled: false)])
        #expect(h.setting?.mode == .ship)
        try await Base.drain(h)
    }

    /// A write crowd decided on before the operator changed the setting.
    @Test func aWriteTheSettingNoLongerWantsIsDropped() async throws {
        let h = Base.harness(setting: .ship)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr(labeled: false)])
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .hold)
        await Base.settle()
        try await Base.waitFor { h.tracker.autoMerge.labelWriting.isEmpty }
        #expect(h.shell.labels.isEmpty)
        #expect(h.setting?.mode == .hold)
    }

    // MARK: - A session that moves to another PR

    /// A label speaks for its own PR. A setting someone chose for the session
    /// goes with it.
    @Test(arguments: [(SessionAutonomy.Source.label, SessionAutonomy.ask), (.set, .ship)])
    func onlyAChosenSettingFollowsASessionToAnotherPR(source: SessionAutonomy.Source, expected: SessionAutonomy) {
        let first = "https://github.com/acme/tools/pull/41"
        let sync = AutoMergeController.syncLabel(
            sharing: [(
                stored: .init(mode: .ship, source: source, label: .init(prURL: first, present: true)),
                start: .init(mode: .ask, source: .default))],
            prURL: Base.prURL, labeled: false, settling: false)
        #expect(sync?.setting.mode == expected)
        #expect(sync?.write == (expected == .ship ? true : nil))
    }

    // MARK: - Hold and a reviewer on another Crow

    /// The other Crow's `merge-gate` can't see this session's setting, so its
    /// reviewer adds `ci:full`. This one takes it off again.
    @Test func aHoldPRLosesTheSuiteLabelAnotherCrowAdded() async throws {
        let h = Base.harness(setting: .hold, shell: GitHub(labels: ["ci:full"]))
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr(labeled: false, otherLabels: ["ci:full"])])
        try await Base.waitFor { h.shell.labels.isEmpty }
        #expect(h.setting?.mode == .hold)
    }

    @Test func onlyHoldLosesTheSuiteLabel() async throws {
        for setting in [SessionAutonomy.ship, .ask] {
            let h = Base.harness(setting: setting, shell: GitHub(labels: ["ci:full"]))
            h.tracker.autoMerge.applyAutoMerge(viewerPRs: [
                Base.pr(labeled: setting == .ship, otherLabels: ["ci:full"]),
            ])
            await Base.settle()
            #expect(h.shell.labels == ["ci:full"])
            try await Base.drain(h)
        }
    }

    /// `crow:merge` coming off first would start a full suite.
    @Test func holdTakesTheSuiteLabelOffFirst() async throws {
        let order = ["ci:full", "crow:merge"]
        let chosen = Base.harness(setting: .ship, shell: GitHub(labels: ["crow:merge", "ci:full"]))
        _ = try await chosen.tracker.setMergeSetting(sessionID: chosen.session.id, to: .hold)
        #expect(chosen.calls(with: "--remove-label").compactMap(\.last) == order)

        let polled = Base.harness(setting: .hold, shell: GitHub(labels: ["crow:merge", "ci:full"]))
        polled.state.sessions[0].mergeSetting?.label = .init(prURL: Base.prURL, present: true)
        polled.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr(otherLabels: ["ci:full"])])
        try await Base.waitFor { polled.shell.labels.isEmpty }
        #expect(polled.calls(with: "--remove-label").compactMap(\.last) == order)
    }

    // MARK: - Ship chosen while the PR has ci:full

    /// An approved PR with `ci:full` and no `crow:merge`, on Ask me.
    private func approvedWithSuite(checks: String = "SUCCESS") -> (h: Base.Harness, pr: PRRecord) {
        let h = Base.harness(setting: .ask, shell: GitHub(labels: ["ci:full"], latestReviewStates: ["APPROVED"]))
        h.shell.crowSession = h.session.id
        let pr = Base.pr(
            labeled: false, reviewDecision: "APPROVED", checksState: checks, otherLabels: ["ci:full"])
        h.tracker.autoMerge.targetedPRFetch = { _ in .init(prs: [pr], complete: true, events: []) }
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [pr])
        return (h, pr)
    }

    /// The label would run the suite again (corveil#6430).
    @Test(arguments: [true, false])
    func shipMergesAGreenPRWithoutTouchingItsLabels(verb: Bool) async throws {
        let (h, _) = approvedWithSuite()
        if verb {
            #expect(try await h.tracker.addMergeLabel(sessionID: h.session.id) == nil)
        } else {
            #expect(try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship).isEmpty)
        }
        try await Base.waitFor { h.calls(with: "--match-head-commit").count == 1 }
        try await Base.drain(h)
        #expect(h.shell.labels == ["ci:full"])
        #expect(h.setting?.mode == .ship)
    }

    @Test func shipWaitsForARunningSuiteThenMerges() async throws {
        let (h, running) = approvedWithSuite(checks: "PENDING")
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [running])
        await Base.settle()
        #expect(h.calls(with: "--match-head-commit").isEmpty)
        #expect(h.state.autoMergeState[h.session.id]?.message.contains("its checks aren't all passing") == true)
        #expect(h.state.autoMergeState[h.session.id]?.message.contains("crow:merge") == false)

        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [
            Base.pr(labeled: false, reviewDecision: "APPROVED", otherLabels: ["ci:full"]),
        ])
        try await Base.waitFor { h.calls(with: "--match-head-commit").count == 1 }
        try await Base.drain(h)
        #expect(h.shell.labels == ["ci:full"])
    }

    /// `crow merge-gate`, which an agent and the queue script read, agrees.
    @Test func theGateReportNeedsNoLabelOnceShipped() async throws {
        let (h, _) = approvedWithSuite(checks: "PENDING")
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship)
        #expect(try await h.tracker.mergeGate(prURL: Base.prURL).verdict.pass)
        // Nobody else's Crow can know, so without the session it still does.
        h.state.sessions = []
        #expect(try await h.tracker.mergeGate(prURL: Base.prURL).verdict.reasons.contains(.noMergeLabel))
    }

    /// Without an approval nothing changes: it never merges.
    @Test func anUnapprovedPRStillWaits() async throws {
        let h = Base.harness(setting: .ask, shell: GitHub(labels: ["ci:full"]))
        h.shell.crowSession = h.session.id
        let pr = Base.pr(labeled: false, reviewDecision: "REVIEW_REQUIRED", otherLabels: ["ci:full"])
        h.tracker.autoMerge.targetedPRFetch = { _ in .init(prs: [pr], complete: true, events: []) }
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [pr])
        await Base.settle()
        #expect(h.calls(with: "--match-head-commit").isEmpty)
        #expect(h.shell.labels == ["ci:full"])
    }

    @Test func theLabelGoesOnOnceTheSuiteLabelIsOff() async throws {
        let (h, _) = approvedWithSuite(checks: "PENDING")
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [
            Base.pr(labeled: false, reviewDecision: "APPROVED", checksState: "FAILURE"),
        ])
        try await Base.waitFor { h.setting?.label?.present == true }
        #expect(h.shell.labels.contains("crow:merge"))
    }

    /// A label Crow or a person did put on, and a person took off, is a
    /// person's no, with `ci:full` or without.
    @Test func aLabelTakenOffOnGitHubStillStopsTheMerge() async throws {
        let h = Base.harness(
            setting: .ship, shell: GitHub(labels: ["ci:full"], latestReviewStates: ["APPROVED"]))
        h.shell.crowSession = h.session.id
        h.state.sessions[0].mergeSetting?.label = .init(prURL: Base.prURL, present: true)
        let pr = Base.pr(labeled: false, reviewDecision: "APPROVED", otherLabels: ["ci:full"])
        // Before a poll has settled the setting, then after.
        h.tracker.autoMerge.evaluateAutoMerge(session: h.state.sessions[0], byURL: [Base.prURL: pr])
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [pr])
        await Base.settle()
        #expect(h.setting?.mode == .ask)
        #expect(h.calls(with: "--match-head-commit").isEmpty)
    }

    // MARK: - A PR the poll read without its reviews

    @Test(arguments: ["APPROVED", ""])
    func aShipPRReadWithoutItsReviewsMerges(decision: String) async throws {
        let h = Base.harness(setting: .ship, shell: GitHub(latestReviewStates: ["APPROVED"]))
        h.shell.crowSession = h.session.id
        let stale = Base.pr(reviewDecision: decision, reviewsFetched: false)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [stale])
        try await Base.waitFor { h.calls(with: "--match-head-commit").count == 1 }
        try await Base.drain(h)
        #expect(h.calls(with: "--match-head-commit").first?.contains("abc1234def5678") == true,
                "the head its approval was read with")
    }

    @Test func theFullReadStillHoldsAnUnapprovedPR() async throws {
        let h = Base.harness(setting: .ship)
        let stale = Base.pr(reviewsFetched: false)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [stale])
        try await Base.waitFor { h.state.autoMergeState[h.session.id]?.reason == "merge-gate-hold" }
        #expect(h.state.autoMergeState[h.session.id]?.message.contains("it isn't approved") == true)
        #expect(!h.tracker.autoMergeInFlight.contains(Base.prURL), "the next poll looks again")
        #expect(h.shell.writes.isEmpty)
    }

    @Test func aFailedFullReadSaysSoAndIsTriedAgain() async throws {
        let h = Base.harness(
            setting: .ship, shell: GitHub(latestReviewStates: ["APPROVED"], failing: ["squashMergeAllowed"]))
        h.shell.crowSession = h.session.id
        let stale = Base.pr(reviewDecision: "APPROVED", reviewsFetched: false)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [stale])
        try await Base.waitFor {
            h.state.autoMergeState[h.session.id]?.message.contains("its reviews weren't read") == true
        }
        h.shell.failing = []
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [stale])
        try await Base.waitFor { h.calls(with: "--match-head-commit").count == 1 }
        try await Base.drain(h)
    }

    /// Nothing is read for a PR that can't merge whatever its reviews say.
    @Test func aPRHeldByAnythingElseCostsNoRead() async {
        for pr in [
            Base.pr(checksState: "PENDING", reviewsFetched: false),
            Base.pr(isDraft: true, reviewsFetched: false),
            Base.pr(reviewDecision: "REVIEW_REQUIRED", reviewsFetched: false),
        ] {
            let h = Base.harness(setting: .ship)
            h.tracker.autoMerge.applyAutoMerge(viewerPRs: [pr])
            await Base.settle()
            #expect(h.shell.calls.isEmpty)
        }
    }

    @Test func choosingShipMergesAnApprovedPRAtOnce() async throws {
        let h = Base.harness(setting: .ask, shell: GitHub(latestReviewStates: ["APPROVED"]))
        h.shell.crowSession = h.session.id
        let stale = Base.pr(labeled: false, reviewDecision: "APPROVED", reviewsFetched: false)
        h.tracker.autoMerge.targetedPRFetch = { _ in .init(prs: [stale], complete: true, events: []) }
        let warnings = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship)
        #expect(warnings.isEmpty)
        try await Base.waitFor { h.calls(with: "--match-head-commit").count == 1 }
        try await Base.drain(h)
    }

    @Test func anAskMePRReadWithoutItsReviewsAsksOnceApproved() async throws {
        let h = Base.harness(setting: .ask, shell: GitHub(latestReviewStates: ["APPROVED"]))
        let stale = Base.pr(labeled: false, reviewsFetched: false)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [stale])
        try await Base.waitFor { h.state.mergeAsks[h.session.id] != nil }
        let reads = h.shell.calls.count
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [stale])
        await Base.settle()
        #expect(h.state.mergeAsks[h.session.id] != nil, "it stays while the next read waits")
        #expect(h.shell.calls.count == reads, "not on every poll")
        #expect(h.shell.writes.isEmpty)
    }

    // MARK: - A repo with no CI

    @Test func aPRWithNoChecksSaysHowToMergeIt() {
        let h = Base.harness(setting: .ship)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr(reviewDecision: "APPROVED", checksState: "")])
        let message = h.state.autoMergeState[h.session.id]?.message
        #expect(message?.contains("no CI, merge it on GitHub") == true)
    }
}
