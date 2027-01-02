import Foundation
import Testing
@testable import CrowCore

/// Counting what each merge costs (crow#1982). Every repo, PR and time here is
/// invented.
@Suite("Merge numbers (crow#1982)")
struct MergeNumbersTests {
    static let day = "2026-03-10"
    static let start = MergeNumbers.start(ofDay: day)!
    /// Well after `day`, so it is complete.
    static let later = start.addingTimeInterval(3 * 86_400)

    static func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    static func run(_ id: Int, _ minutes: Double, sha: String = "a", branch: String = "b1", workflow: String = "test.yml")
        -> MergeNumbers.Run {
        .init(id: id, workflow: workflow, branch: branch, sha: sha, createdAt: at(minutes))
    }

    static func label(_ minutes: Double, _ name: String, on: Bool = true) -> MergeNumbers.LabelEvent {
        .init(at: at(minutes), name: name, added: on)
    }

    static func review(
        _ minutes: Double, _ verdict: MergeNumbers.Review.Verdict = .approved, by reviewer: String = "kim",
        on commit: String? = nil
    ) -> MergeNumbers.Review {
        .init(at: at(minutes), reviewer: reviewer, verdict: verdict, commit: commit)
    }

    static func count(
        _ runs: [MergeNumbers.Run], _ prs: [MergeNumbers.PR], gated: Bool = true, held: [MergeNumbers.SettingSpan] = [],
        heldSince: Date? = start.addingTimeInterval(-86_400), now: Date = later
    ) -> MergeNumbers.Day {
        MergeNumbers.count(
            runs: runs, prs: prs, labelGated: gated, held: held, heldSince: heldSince, days: [day], now: now)[0]
    }

    // MARK: Full suites

    @Test func onAGatedRepoOnlyRunsWithTheLabelOnCount() {
        let pr = MergeNumbers.PR(
            number: 1, branch: "b1", createdAt: Self.at(0), mergedAt: Self.at(60),
            labelEvents: [
                Self.label(1, "crow:merge"), Self.label(20, "ci:full"), Self.label(25, "docs"),
                Self.label(30, "ci:full", on: false),
            ],
            pushes: ["a": .init(at: Self.at(0), isBranchUpdate: false)], reviews: [Self.review(19), Self.review(40)])
        let day = Self.count([Self.run(1, 0), Self.run(2, 1), Self.run(3, 20), Self.run(4, 25), Self.run(5, 30)], [pr])
        #expect(day.suites == 2)
        #expect(day.merged == 1)
        #expect(day.waits == [41], "from the first approval, as it was on Ship already")
        #expect(day.personWaits == [0])
        #expect(day.complete)
    }

    @Test func theLabelsStateIsReadBackFromTheFirstEventWeHave() {
        let pr = MergeNumbers.PR(
            number: 1, branch: "b1", createdAt: Self.at(0), labelEvents: [Self.label(30, "CI:Full", on: false)])
        #expect(Self.count([Self.run(1, 10), Self.run(2, 40)], [pr]).suites == 1)
    }

    @Test func elsewhereOneEventsWorkflowsAreOneSuite() {
        let pr = MergeNumbers.PR(number: 1, branch: "b1", createdAt: Self.at(0))
        let day = Self.count(
            [
                Self.run(1, 0), Self.run(2, 0.1, workflow: "lint.yml"),
                Self.run(3, 0.5), Self.run(4, 0.5, workflow: "lint.yml"),
                Self.run(5, 30, sha: "c"), Self.run(6, 45, sha: "c", workflow: "lint.yml"),
            ], [pr], gated: false)
        #expect(day.suites == 4)
    }

    @Test func aGatedRunWhosePRIsMissingIsSaidNotCounted() {
        let day = Self.count([Self.run(1, 5, branch: "gone")], [])
        #expect(day.suites == 0)
        #expect(day.unmatchedRuns == 1)
        #expect(Self.count([Self.run(1, 5, branch: "gone")], [], gated: false).suites == 1)
    }

    @Test func aBranchUsedTwiceBelongsToThePROpenAtTheTime() {
        let old = MergeNumbers.PR(
            number: 1, branch: "b1", createdAt: Self.at(0), mergedAt: Self.at(10), labelEvents: [Self.label(0, "ci:full")])
        let new = MergeNumbers.PR(number: 2, branch: "b1", createdAt: Self.at(20))
        #expect(Self.count([Self.run(1, 5), Self.run(2, 25, sha: "z")], [old, new]).suites == 1)
    }

    // MARK: Suites nobody asked for

    static let heldPR = MergeNumbers.PR(
        number: 7, branch: "b1", createdAt: at(0),
        labelEvents: [label(0, "ci:full"), label(50, "docs"), label(70, "ci:full", on: false), label(71, "ci:full")],
        pushes: [
            "a": .init(at: at(0), isBranchUpdate: false), "u": .init(at: at(30), isBranchUpdate: true),
            "w": .init(at: at(90), isBranchUpdate: false),
        ])
    static let heldRuns = [
        run(1, 0), run(2, 30, sha: "u"), run(3, 50, sha: "u"), run(4, 71, sha: "u"), run(5, 90, sha: "w"),
    ]

    @Test func updatesAndOtherLabelsAreUnaskedOnAHeldPR() {
        let day = Self.count(Self.heldRuns, [Self.heldPR], held: [.init(pr: 7, from: Self.at(-60))])
        #expect(day.suites == 5)
        #expect(day.unasked?.map(\.cause) == ["branch update", "docs"], "work and ci:full are asked for")
        #expect(day.branchUpdates == 1)
    }

    @Test func nothingIsUnaskedWhileThePRIsNotHeld() {
        #expect(Self.count(Self.heldRuns, [Self.heldPR], held: [.init(pr: 8, from: Self.at(-60))]).unasked == [])
        let span = MergeNumbers.SettingSpan(pr: 7, from: Self.at(40), to: Self.at(60))
        #expect(Self.count(Self.heldRuns, [Self.heldPR], held: [span]).unasked?.map(\.cause) == ["docs"])
    }

    @Test func aDayWithNoHeldPRDoesntReadAsZero() {
        #expect(Self.count(Self.heldRuns, [Self.heldPR]).unasked == nil)
        let over = MergeNumbers.SettingSpan(pr: 7, from: Self.at(-90), to: Self.at(-60))
        #expect(Self.count(Self.heldRuns, [Self.heldPR], held: [over]).unasked == nil)
        #expect(Self.count(Self.heldRuns, [Self.heldPR], heldSince: nil).unasked == nil, "before they were noted")
    }

    @Test func aLabelOnAnOldCommitIsTheCauseEvenAsItsFirstKnownRun() {
        let pr = MergeNumbers.PR(
            number: 7, branch: "b1", createdAt: Self.at(-900),
            labelEvents: [Self.label(-800, "ci:full"), Self.label(5, "docs")],
            pushes: ["u": .init(at: Self.at(-700), isBranchUpdate: true)])
        let day = Self.count([Self.run(1, 5, sha: "u")], [pr], held: [.init(pr: 7, from: Self.at(-900))])
        #expect(day.unasked?.map(\.cause) == ["docs"])
    }

    @Test func rebasesAndMergesFromTheBaseAreUpdates() {
        let a = (authored: "t1", subject: "Add prices", additions: 10, deletions: 2)
        #expect(MergeNumbers.isRebase(before: a, after: a))
        #expect(!MergeNumbers.isRebase(before: a, after: (authored: "t1", subject: "Add prices", additions: 14, deletions: 2)))
        #expect(!MergeNumbers.isRebase(before: a, after: (authored: "t2", subject: "Fix rounding", additions: 10, deletions: 2)))
        for subject in ["Merge branch 'main' into b1", "Merge remote-tracking branch 'origin/main'", "Merge main; fix numbering"] {
            #expect(MergeNumbers.isMergeSubject(subject))
        }
        for subject in ["Merge two price tables", "Merged the exporters", "Add a merge button"] {
            #expect(!MergeNumbers.isMergeSubject(subject))
        }
    }

    // MARK: Who a PR waited for

    /// A PR approved at minute 100 and merged at 400.
    static func approved(
        _ labels: [MergeNumbers.LabelEvent] = [], drafts: [MergeNumbers.DraftEvent] = []
    ) -> MergeNumbers.PR {
        .init(
            number: 7, branch: "b1", createdAt: at(0), mergedAt: at(400), labelEvents: labels,
            reviews: [review(100), review(200)], draftEvents: drafts)
    }

    static func waits(_ pr: MergeNumbers.PR, shipped: [MergeNumbers.SettingSpan] = []) -> [Double?] {
        pr.waits(shipped: shipped).map { [$0.crow, $0.person] } ?? []
    }

    @Test func crowsClockStartsWhenAPersonChoosesShip() {
        #expect(Self.waits(Self.approved([Self.label(390, "crow:merge")])) == [10, 290])
        #expect(Self.waits(Self.approved([Self.label(50, "Crow:Merge")])) == [300, 0], "on Ship before the approval")
        #expect(Self.waits(Self.approved([Self.label(390, "docs")])) == [nil, 300])
    }

    @Test func itStopsWhileThePRIsOffShipAgain() {
        let labels = [
            Self.label(110, "crow:merge"), Self.label(150, "crow:merge", on: false), Self.label(380, "crow:merge"),
        ]
        #expect(Self.waits(Self.approved(labels)) == [60, 240])
        // The timeline's start is cut off: it was on before it came off.
        #expect(Self.waits(Self.approved([Self.label(150, "crow:merge", on: false)])) == [50, 250])
    }

    @Test func shipThatCrowdNotedCountsWithoutTheLabel() {
        let other = MergeNumbers.SettingSpan(pr: 8, from: Self.at(0))
        #expect(Self.waits(Self.approved(), shipped: [other]) == [nil, 300])
        #expect(Self.waits(Self.approved(), shipped: [other, .init(pr: 7, from: Self.at(340))]) == [60, 240])
        let ended = MergeNumbers.SettingSpan(pr: 7, from: Self.at(90), to: Self.at(130))
        #expect(Self.waits(Self.approved(), shipped: [ended]) == [30, 270])
        // Noted a minute after the label: the two count once.
        let both = Self.approved([Self.label(340, "crow:merge")])
        #expect(Self.waits(both, shipped: [.init(pr: 7, from: Self.at(341))]) == [60, 240])
    }

    @Test func aDraftWaitsForThePersonWhoMarksItReady() {
        let ship = [Self.label(120, "crow:merge")]
        #expect(Self.waits(Self.approved(ship, drafts: [.init(at: Self.at(390), draft: false)])) == [10, 290])
        #expect(Self.waits(Self.approved(ship, drafts: [
            .init(at: Self.at(200), draft: true), .init(at: Self.at(300), draft: false),
        ])) == [180, 120])
    }

    // MARK: Another review

    /// On Ship from the start, first approved at minute 100 and merged at 400.
    static func shipped(
        reviews: [MergeNumbers.Review], pushes: [String: MergeNumbers.Push] = [:],
        requests: [MergeNumbers.ReviewRequest] = []
    ) -> MergeNumbers.PR {
        .init(
            number: 7, branch: "b1", createdAt: at(0), mergedAt: at(400), labelEvents: [label(0, "crow:merge")],
            pushes: pushes.merging(["a": push(0, place: 0)]) { a, _ in a }, reviews: reviews, reviewRequests: requests)
    }

    static func push(_ minutes: Double, update: Bool = false, work: Double? = nil, place: Int? = nil)
        -> MergeNumbers.Push {
        .init(at: at(minutes), isBranchUpdate: update, workAt: work.map(at), place: place)
    }

    static func request(_ minutes: Double, _ reviewer: String? = "kim", removed: Bool = false)
        -> MergeNumbers.ReviewRequest {
        .init(at: at(minutes), reviewer: reviewer, removed: removed)
    }

    @Test func newWorkAfterAnApprovalWaitsForThePersonWhoReviewsIt() {
        // A red check's fix at 150, asked for at 160, approved at 250.
        let pr = Self.shipped(
            reviews: [Self.review(100, on: "a"), Self.review(250, on: "b")], pushes: ["b": Self.push(150)],
            requests: [Self.request(160)])
        #expect(Self.waits(pr) == [200, 100])
        // Crow's own clock covers the red check, the suite, the queue and the merge.
        #expect(Self.waits(Self.shipped(reviews: [Self.review(100, on: "a")])) == [300, 0])
    }

    @Test func aBranchUpdateWaitsForNobodyWhileGitHubKeepsTheApproval() {
        let updates = ["u1": Self.push(150, update: true), "u2": Self.push(300, update: true)]
        #expect(Self.waits(Self.shipped(reviews: [Self.review(100, on: "u2")], pushes: updates)) == [300, 0])
        // Kept through the first and not the second, as the gate would see it.
        #expect(Self.waits(Self.shipped(reviews: [Self.review(100, on: "u1")], pushes: updates)) == [200, 100])
        // Even a push that looks like new work, when GitHub kept it.
        #expect(Self.waits(Self.shipped(reviews: [Self.review(100, on: "b")], pushes: ["b": Self.push(150)])) == [300, 0])
    }

    @Test func anApprovalOfACommitWeDontKnowEndsWithNewWorkOnly() {
        for commit in [nil, "gone"] {
            let reviews = [Self.review(100, on: commit)]
            #expect(Self.waits(Self.shipped(reviews: reviews, pushes: ["u": Self.push(150, update: true)])) == [300, 0])
            #expect(Self.waits(Self.shipped(reviews: reviews, pushes: ["b": Self.push(150)])) == [50, 250])
        }
    }

    /// An agent writes a fix, Crow updates the branch and GitHub keeps the
    /// approval, and the agent replays its fix on top: the fix is older than
    /// the update by its author date, and nobody reviewed it.
    @Test func aCommitAfterTheApprovedOneEndsTheApprovalWhateverItsDate() {
        let update = Self.push(150, update: true, place: 1)
        let pr = Self.shipped(
            reviews: [Self.review(100, on: "u")], pushes: ["u": update, "b": Self.push(160, work: 140, place: 2)])
        #expect(Self.waits(pr) == [60, 240])
        // The update itself may carry a later time than the commit on top.
        let late = Self.shipped(
            reviews: [Self.review(100, on: "u")], pushes: ["u": update, "b": Self.push(149, work: 149, place: 2)])
        #expect(Self.waits(late) == [49, 251])
        // Commits under the kept head came with it, whatever their dates.
        let under = Self.shipped(
            reviews: [Self.review(100, on: "u")], pushes: ["b": Self.push(155, place: 1), "u": Self.push(150, place: 2)])
        #expect(Self.waits(under) == [300, 0])
        // A head pushed after the kept one and replaced since has no place.
        let replaced = Self.shipped(
            reviews: [Self.review(100, on: "u")],
            pushes: ["u": update, "old": Self.push(160), "new": Self.push(200, place: 2)])
        #expect(Self.waits(replaced) == [60, 240])
    }

    /// A rebase gives the commits under the newest new times, and they never
    /// were the head.
    @Test func aRebasedOlderCommitIsNotNewWork() {
        let rebased = ["b": Self.push(150, work: 0), "c": Self.push(151, update: true)]
        #expect(Self.waits(Self.shipped(reviews: [Self.review(100)], pushes: rebased)) == [300, 0])
        let objection = [Self.review(100), Self.review(120, .changesRequested)]
        #expect(Self.waits(Self.shipped(reviews: objection, pushes: rebased)) == [300, 0])
    }

    @Test func afterAChangeRequestTheFixIsTheAgentsTime() {
        let reviews = [Self.review(100, on: "a"), Self.review(120, .changesRequested, on: "a"), Self.review(300, on: "b")]
        // The branch update at 130 answers nothing. Fixed at 180, approved at 300.
        let pushes = ["u": Self.push(130, update: true), "b": Self.push(180)]
        #expect(Self.waits(Self.shipped(reviews: reviews, pushes: pushes)) == [180, 120])
        // Asked again with nothing pushed.
        let asked = [Self.review(100, on: "a"), Self.review(120, .changesRequested, on: "a"), Self.review(300, on: "a")]
        for reviewer in ["kim", nil] {
            #expect(Self.waits(Self.shipped(reviews: asked, requests: [Self.request(140, reviewer)])) == [140, 160])
        }
        #expect(Self.waits(Self.shipped(reviews: asked, requests: [Self.request(140, "lee")])) == [200, 100],
                "the fix stays the agent's, and then lee's review is missing")
    }

    @Test func oneReviewersApprovalDoesNotAnswerAnothersChangeRequest() {
        let reviews = [
            Self.review(100, on: "a"), Self.review(120, .changesRequested, by: "lee", on: "a"), Self.review(200, on: "b"),
            Self.review(260, by: "lee", on: "b"),
        ]
        #expect(Self.waits(Self.shipped(reviews: reviews, pushes: ["b": Self.push(150)])) == [190, 110])
    }

    @Test func aReviewAskedForHoldsThePRUntilItIsGiven() {
        let approval = Self.review(100, on: "a")
        let asked = [Self.request(50, "kim"), Self.request(50, "lee")]
        #expect(Self.waits(Self.shipped(reviews: [approval], requests: asked)) == [nil, 300], "merged without it")
        // A comment answers a person's request, as on GitHub, and not a team's.
        let comment = Self.review(150, .comment, by: "lee")
        #expect(Self.waits(Self.shipped(reviews: [approval, comment], requests: asked)) == [250, 50])
        #expect(Self.waits(Self.shipped(reviews: [approval, comment], requests: [Self.request(110, nil)])) == [10, 290])
        #expect(Self.waits(Self.shipped(
            reviews: [approval, Self.review(160, by: "lee", on: "a")], requests: [Self.request(110, nil)])) == [250, 50])
        #expect(Self.waits(Self.shipped(
            reviews: [approval], requests: [Self.request(110, "lee"), Self.request(130, "lee", removed: true)])) == [280, 20])
        // Two teams, one no longer asked; then the other isn't either.
        let teams = [Self.request(110, nil), Self.request(110, nil), Self.request(120, nil, removed: true)]
        #expect(Self.waits(Self.shipped(reviews: [approval], requests: teams)) == [10, 290])
        #expect(Self.waits(Self.shipped(
            reviews: [approval], requests: teams + [Self.request(200, nil, removed: true)])) == [210, 90])
    }

    @Test func aDismissedReviewNoLongerCounts() {
        var approval = Self.review(100, on: "a")
        approval.dismissedAt = Self.at(150)
        #expect(Self.waits(Self.shipped(reviews: [approval, Self.review(250, on: "a")])) == [200, 100])
        var objection = Self.review(120, .changesRequested, by: "lee", on: "a")
        objection.dismissedAt = Self.at(200)
        #expect(Self.waits(Self.shipped(
            reviews: [Self.review(100, on: "a"), objection], pushes: ["u": Self.push(130, update: true)])) == [100, 200],
            "then the update the approval wasn't kept through still needs a review")
        #expect(Self.waits(Self.shipped(reviews: [Self.review(100, on: "a"), objection])) == [300, 0])
    }

    @Test func notOnShipStaysAPersonsTimeDuringAFix() {
        var pr = Self.shipped(
            reviews: [Self.review(100, on: "a"), Self.review(120, .changesRequested, on: "a"), Self.review(300, on: "b")],
            pushes: ["b": Self.push(180)])
        pr.labelEvents = [Self.label(150, "crow:merge")]
        #expect(Self.waits(pr) == [130, 170])
    }

    /// There the gate judges an approval of an older commit as no review.
    @Test func aRepoThatMergesWithoutReviewWaitsOnlyForAskedOrObjectingReviewers() {
        func waits(_ pr: MergeNumbers.PR) -> [Double?] {
            pr.waits(shipped: [], mergesWithoutReview: true).map { [$0.crow, $0.person] } ?? []
        }
        let approval = Self.review(100, on: "a")
        let fix = ["b": Self.push(150)]
        #expect(waits(Self.shipped(reviews: [approval], pushes: fix)) == [300, 0])
        var required = Self.shipped(reviews: [approval], pushes: fix)
        required.hasReviewDecision = true
        #expect(waits(required) == [50, 250], "the gate never skips a review GitHub requires")
        #expect(waits(Self.shipped(reviews: [approval], pushes: fix, requests: [Self.request(160)])) == [60, 240])
        #expect(waits(Self.shipped(reviews: [approval, Self.review(120, .changesRequested, on: "a")], pushes: fix)) == [50, 250])
    }

    @Test func aPersonsWaitIsShownAndNeverAlerts() {
        // Six quick days, then one on which every PR waited ten hours for Ship.
        let days = MergeNumbers.days(endingAt: Self.start, count: 7).enumerated().map { i, day in
            MergeNumbers.Day(
                day: day, suites: 5, merged: 5, waits: Array(repeating: 9, count: 5),
                personWaits: i < 6 ? [0, 0, 0, 5, 7] : Array(repeating: 600, count: 5))
        }
        #expect(MergeNumbers.value(.personWait, over: [days[0]]) == 6, "over the PRs that waited for one")
        #expect(MergeNumbers.neededPerson(over: [days[0]]) == 2)
        #expect(MergeNumbers.neededPerson(over: days) == 17)
        #expect(MergeNumbers.value(.personWait, over: [days[6]]) == 600)
        #expect(MergeNumbers.Metric.personWait.target == nil)
        #expect(MergeNumbers.alerts(days, standing: [], now: Self.evening).isEmpty)
        // The same ten hours after Ship do alert.
        var slow = days
        slow[6].waits = Array(repeating: 600, count: 5)
        #expect(MergeNumbers.alerts(slow, standing: [], now: Self.evening).map(\.metric) == [.wait])
    }

    /// A day counted by an older rule has some of a person's time in `waits`.
    @Test func aWaitCountedByAnOlderRuleIsUnknownNotZero() {
        let old = MergeNumbers.Day(day: "2026-03-09", suites: 6, merged: 3, waits: [840], personWaits: nil)
        let new = MergeNumbers.Day(day: Self.day, suites: 2, merged: 2, waits: [9, 9], personWaits: [0, 5])
        for days in [[old], [old, new]] {
            #expect(MergeNumbers.neededPerson(over: days) == nil, "a part isn't given as the whole")
            #expect(MergeNumbers.value(.wait, over: days) == nil)
            #expect(MergeNumbers.value(.personWait, over: days) == nil)
        }
        #expect(MergeNumbers.value(.suites, over: [old]) == 2)
        // With no merges there is nothing to split.
        let quiet = MergeNumbers.Day(day: "2026-03-09", personWaits: nil)
        #expect(MergeNumbers.neededPerson(over: [quiet, new]) == 1)
        #expect(MergeNumbers.value(.wait, over: [quiet, new]) == 9)
    }

    // MARK: Missing data

    @Test func aDayWithNoMergesHasNoRates() {
        let day = Self.count([Self.run(1, 5)], [], gated: false, held: [.init(pr: 7, from: Self.at(-60))])
        #expect(day.suites == 1)
        for metric in [MergeNumbers.Metric.suites, .branchUpdates, .wait, .personWait] {
            #expect(MergeNumbers.value(metric, over: [day]) == nil)
        }
        #expect(MergeNumbers.value(.unasked, over: [day]) == 0, "a PR was held, and there was no such suite")
    }

    @Test func aMergeNobodyApprovedHasNoWait() {
        let pr = MergeNumbers.PR(number: 1, branch: "b1", createdAt: Self.at(0), mergedAt: Self.at(9))
        let day = Self.count([], [pr])
        #expect(day.merged == 1)
        #expect(MergeNumbers.value(.wait, over: [day]) == nil)
        #expect(MergeNumbers.value(.suites, over: [day]) == 0)
    }

    @Test func todayIsNotComplete() {
        #expect(!Self.count([], [], now: Self.at(600)).complete)
        #expect(!Self.count([], [], now: Self.at(1_445)).complete, "GitHub's reads lag a little")
        #expect(MergeNumbers.days(endingAt: Self.at(600), count: 3) == ["2026-03-08", "2026-03-09", "2026-03-10"])
    }

    // MARK: Alerts

    /// Days ending at `day`, newest last: suites per day with `merged` merges.
    static func history(_ suites: [Int], merged: Int = 5) -> [MergeNumbers.Day] {
        zip(MergeNumbers.days(endingAt: start, count: suites.count), suites).map {
            .init(day: $0, suites: $1, merged: merged)
        }
    }

    static let evening = at(1_200)

    @Test func aJumpOverTheReposOwnNormalAlertsOnce() throws {
        let days = Self.history([10, 10, 9, 11, 10, 10, 20])
        let first = MergeNumbers.alerts(days, standing: [], now: Self.evening)
        #expect(first.map(\.metric) == [.suites])
        let alert = try #require(first.first)
        #expect(alert.value == 4)
        #expect(alert.normal == 2)
        #expect(alert.sentence == "4 full suites per merged PR. Normal here is 2.")
        let rounded = MergeNumbers.Alert(metric: .suites, since: Self.start, value: 12.43, normal: 3.25)
        #expect(rounded.sentence == "12.4 full suites per merged PR. Normal here is 3.3.")
        #expect(MergeNumbers.shown(3.25) == 3.3, "as the Scorecard shows it")
        let wait = MergeNumbers.Alert(metric: .wait, since: Self.start, value: 179, normal: 8.85)
        #expect(wait.sentence == "2h 59m from Ship to merge. Normal here is 9m.")

        let again = MergeNumbers.alerts(days, standing: first, now: Self.evening.addingTimeInterval(3_600))
        #expect(again == first, "the same item, since the same moment")
    }

    @Test func aStandingAlertKeepsItsNormalAndClearsOnRecovery() {
        let days = Self.history([10, 10, 9, 11, 10, 10, 20])
        let raised = MergeNumbers.alerts(days, standing: [], now: Self.evening)
        // Six more bad days: the median day is now a bad one.
        let later = Self.evening.addingTimeInterval(6 * 86_400)
        func shifted(_ last: Int) -> [MergeNumbers.Day] {
            zip(MergeNumbers.days(endingAt: later, count: 13), [10, 10, 9, 11, 10, 10] + Array(repeating: 20, count: 6) + [last])
                .map { .init(day: $0, suites: $1, merged: 5) }
        }
        let standing = MergeNumbers.alerts(shifted(20), standing: raised, now: later)
        #expect(standing.first?.normal == 2)
        #expect(standing.first?.since == raised.first?.since)
        #expect(MergeNumbers.alerts(shifted(12), standing: standing, now: later).isEmpty)
    }

    @Test func aQuietDayNeitherClearsNorRepeatsIt() {
        var days = Self.history([10, 10, 9, 11, 10, 10, 20])
        let raised = MergeNumbers.alerts(days, standing: [], now: Self.evening)
        let tomorrow = Self.evening.addingTimeInterval(86_400)
        days.append(.init(day: MergeNumbers.day(of: tomorrow), complete: false))
        #expect(MergeNumbers.alerts(days, standing: raised, now: tomorrow) == raised)
    }

    @Test func tooLittleDataNeverAlerts() {
        #expect(MergeNumbers.alerts([], standing: [], now: Self.evening).isEmpty)
        // A jump with four days to call normal.
        #expect(MergeNumbers.alerts(Self.history([10, 10, 10, 10, 30]), standing: [], now: Self.evening).isEmpty)
        // Two merges a week.
        let sparse = Self.history([1, 1, 1, 1, 1, 1, 9], merged: 0)
        #expect(MergeNumbers.recent(sparse, now: Self.evening) == nil)
        #expect(MergeNumbers.alerts(sparse, standing: [], now: Self.evening).isEmpty)
    }

    @Test func aRiseWithinTheTargetIsNotAnAlert() {
        #expect(MergeNumbers.alerts(Self.history([3, 3, 3, 3, 3, 3, 7]), standing: [], now: Self.evening).isEmpty)
    }

    @Test func anyUnaskedSuiteAlertsUntilADayHasPassed() throws {
        let suites = [
            MergeNumbers.UnaskedSuite(pr: 7, at: Self.at(60), cause: "branch update"),
            MergeNumbers.UnaskedSuite(pr: 7, at: Self.at(70), cause: "docs"),
        ]
        let days = [MergeNumbers.Day(day: Self.day, suites: 2, unasked: suites)]
        let alert = try #require(MergeNumbers.alerts(days, standing: [], now: Self.at(90)).first)
        #expect(alert.metric == .unasked)
        #expect(alert.since == Self.at(60))
        #expect(alert.sentence == "2 full suites nobody asked for in the last day, on held PR #7. "
            + "Started by a branch update and the docs label.")
        #expect(MergeNumbers.alerts(days, standing: [alert], now: Self.at(60 * 26)).isEmpty)
    }

    @Test func aDaySurvivesTheStore() throws {
        let day = MergeNumbers.Day(day: Self.day, suites: 3, merged: 1, waits: [4.5], unasked: nil, complete: false)
        #expect(try JSONDecoder().decode(MergeNumbers.Day.self, from: JSONEncoder().encode(day)) == day)
    }
}
