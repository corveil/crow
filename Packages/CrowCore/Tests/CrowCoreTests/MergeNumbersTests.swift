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
            pushes: ["a": .init(at: Self.at(0), isBranchUpdate: false)], approvals: [Self.at(19), Self.at(40)])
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
            approvals: [at(100), at(200)], draftEvents: drafts)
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

    /// A day counted before the split has both waits in one number.
    @Test func aWaitFromBeforeTheSplitIsUnknownNotZero() {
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
