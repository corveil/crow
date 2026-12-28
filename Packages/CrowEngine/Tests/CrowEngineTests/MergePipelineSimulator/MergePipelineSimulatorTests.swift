import CrowCore
import Foundation
import Testing
@testable import CrowEngine

/// The merge pipeline, simulated (crow#1974): the real merge train, auto-merge
/// watcher, auto-rebase and re-request watchers and CI queue controller against
/// one fake GitHub, over invented afternoons. Fails when a policy change makes
/// them start more CI, wait longer, or merge what the merge gate would refuse.
///
///     bash scripts/swift-pkg.sh test CrowEngine --filter MergePipelineSimulator
///
/// The limits are the merge train's (crow#1983). Where it doesn't act they are
/// what the code does today: a change that improves one of those numbers lowers
/// its limit in the same PR. `refusedMerges` stays 0.
@Suite("Merge pipeline simulator (crow#1974)", .serialized)
@MainActor
struct MergePipelineSimulatorTests {
    /// The train's: 1.5 suites per merged PR, one branch update per merge, no
    /// unasked suite on a held PR, no merge the gate refuses. Every PR that may
    /// merge has to.
    static func limits(
        merged: Int, suites: Double = 1.5, updates: Double = 1, wait: Double = 60
    ) -> PipelineMetrics {
        PipelineMetrics(
            merged: merged, suitesPerMergedPR: suites, unaskedSuitesOnHeldPRs: 0, unrelatedLabelSuites: 0,
            branchUpdatesPerMerge: updates, medianWait: wait, refusedMerges: 0)
    }

    static let scenarios: [Scenario] = [
        // Four PRs at once, one with a broken suite and one pushed again after
        // its approval, while Crow says each review is running.
        Scenario(
            name: "a red suite and a late push", showsReviewing: true,
            prs: [
                SimulatedPR(number: 1), SimulatedPR(number: 2, opens: 4, brokenContent: [1]),
                SimulatedPR(number: 3, opens: 8, pushes: [30]), SimulatedPR(number: 4, opens: 12),
            ],
            limits: limits(merged: 4)),
        Scenario(
            name: "PR on Hold beside five merges", showsReviewing: true,
            prs: [SimulatedPR(number: 1, setting: .hold)]
                + (2...6).map { SimulatedPR(number: $0, opens: ($0 - 1) * 20) },
            limits: limits(merged: 5)),
        // Pushed again after the approval, in a repo that keeps approvals.
        // A Ship PR waits for an approval of its head, and
        // Crow asks for one long before the reviewer would notice.
        Scenario(
            name: "stale approval",
            settings: .init(dismissesStaleApprovals: false),
            prs: [
                SimulatedPR(number: 1, setting: .ship, pushes: [18]), SimulatedPR(number: 2, opens: 5),
                SimulatedPR(number: 3, opens: 10, setting: .ship),
            ],
            reReviewStarts: 60,
            limits: limits(merged: 3)),
        Scenario(
            name: "eight PRs at once", queue: false,
            prs: (1...8).map { SimulatedPR(number: $0) },
            limits: limits(merged: 8)),
        // The CI queue is on too, and leaves the repo to the train.
        Scenario(
            name: "two Crows, a train each",
            prs: (1...6).map { SimulatedPR(number: $0, crow: $0 % 2, opens: $0 * 2) },
            limits: limits(merged: 6)),
        // Approved with `ci:full` first, Ship chosen later: one PR's suite has
        // passed by then, the other's is still running.
        Scenario(
            name: "Ship chosen after ci:full", reviewerLabels: true,
            prs: [
                SimulatedPR(number: 1, setting: .ask, ships: 40),
                SimulatedPR(number: 2, opens: 60, setting: .ask, ships: 80),
            ],
            limits: limits(merged: 2)),
        Scenario(
            name: "branches needn't be up to date", settings: .init(strict: false),
            prs: (1...8).map { SimulatedPR(number: $0) }, limits: limits(merged: 8)),
    ]

    /// Afternoons past the train's reach, with limits of their own.
    static let others: [Scenario] = [
        // Somebody else adds `ci:full` with every approval, as an older Crow's
        // review skill does. The train takes it off the PRs whose turn it isn't,
        // but each of those suites has started.
        Scenario(
            name: "ci:full added by hand", reviewerLabels: true, showsReviewing: true,
            prs: [
                SimulatedPR(number: 1), SimulatedPR(number: 2, opens: 4, brokenContent: [1]),
                SimulatedPR(number: 3, opens: 8, pushes: [30]), SimulatedPR(number: 4, opens: 12),
            ],
            limits: limits(merged: 4, suites: 2.75)),
    ] + withoutTheTrain

    /// Repos where the train doesn't act. Nobody adds `ci:full` by hand: the
    /// auto-merge watcher does, or the CI queue while it is on (crow#1983).
    static let withoutTheTrain: [Scenario] = [
        Scenario(
            name: "no train, queue off", queue: false, train: false,
            prs: (1...8).map { SimulatedPR(number: $0) },
            limits: limits(merged: 8, suites: 4.5, updates: 3.5, wait: 62.69)),
        Scenario(
            name: "no train, queue on", train: false,
            prs: (1...8).map { SimulatedPR(number: $0) },
            limits: limits(merged: 8, suites: 1, updates: 3.25, wait: 59.19)),
    ]

    @Test func theScenariosStayWithinTheirLimits() async throws {
        var rows: [(name: String, metrics: PipelineMetrics, limits: PipelineMetrics)] = []
        var kept: [[String: Any]] = []
        for scenario in Self.scenarios + Self.others {
            let simulation = try MergePipelineSimulation(scenario)
            let metrics = await simulation.run()
            rows.append((scenario.name, metrics, scenario.limits))
            let over = metrics.violations(of: scenario.limits)
            kept.append(["name": scenario.name, "passed": over.isEmpty])
            #expect(over.isEmpty, "\(scenario.name) is past its limit: \(over.joined(separator: "; "))")
            let others = simulation.github.writers.filter { ($0.writer == .train) != scenario.train }
            #expect(others.isEmpty, "\(scenario.name): not the only writer: \(others)")
        }
        // For the Scorecard (crow#1982), only when evals/run-simulator.sh asks.
        if let path = ProcessInfo.processInfo.environment["CROW_SIMULATOR_RESULT"], !path.isEmpty {
            try JSONSerialization.data(withJSONObject: ["cases": kept]).write(to: URL(fileURLWithPath: path))
        }
        print("Merge pipeline simulator, each number with its limit:\n" + PipelineMetrics.table(rows))
    }

    @Test func theSameScenarioGivesTheSameNumbers() async throws {
        let fanOut = try #require(Self.withoutTheTrain.first)
        let first = try await MergePipelineSimulation(fanOut).run()
        #expect(try await MergePipelineSimulation(fanOut).run() == first)
    }

    // MARK: The numbers can fail

    @Test func everyNumberPastItsLimitIsNamed() {
        let limit = Self.limits(merged: 2, suites: 1, updates: 1, wait: 10)
        #expect(limit.violations(of: limit).isEmpty)
        let over = PipelineMetrics(
            merged: 1, suitesPerMergedPR: 1.5, unaskedSuitesOnHeldPRs: 1, unrelatedLabelSuites: 1,
            branchUpdatesPerMerge: 2, medianWait: 11, refusedMerges: 1)
        #expect(over.violations(of: limit).count == 7)
    }

    /// Zero refused merges in the table means something only if one counts.
    @Test func aMergeTheGateRefusesIsCounted() throws {
        let simulation = try MergePipelineSimulation(Scenario(
            name: "forced merge", prs: [SimulatedPR(number: 1, setting: .hold)],
            limits: Self.limits(merged: 0, suites: 0, updates: 0, wait: 0)))
        let github = simulation.github
        Self.openGreen(github, 1)
        try github.mergeNow(1)
        #expect(simulation.metrics.merged == 1)
        #expect(simulation.metrics.refusedMerges == 1)
    }

    // MARK: GitHub's rules

    /// An approved PR with `crow:merge` and a green full suite.
    static func openGreen(_ github: SimulatedGitHub, _ numbers: Int...) {
        for n in numbers {
            github.open(n, labels: [AutoMergeController.autoMergeLabel])
            github.approve(n)
            github.setLabel(n, CIGateConvention.fullSuiteLabel, on: true)
        }
        github.advance(to: github.now + github.settings.suiteDuration)
    }

    static func state(_ github: SimulatedGitHub, _ n: Int) -> String? { github.record(n)?.mergeStateStatus }

    @Test func aPushOrAnyLabelRestartsTheSuiteWhileCIFullIsOn() {
        let github = SimulatedGitHub()
        github.open(1)
        github.setLabel(1, "docs", on: true)
        #expect(github.suites.isEmpty, "no ci:full, no suite")

        github.setLabel(1, CIGateConvention.fullSuiteLabel, on: true)
        github.setLabel(1, CIGateConvention.fullSuiteLabel, on: true)
        github.setLabel(1, "docs", on: false)
        github.pushContent(1)
        #expect(github.suites.map(\.trigger) == [.fullSuiteLabel, .otherLabel("docs"), .contentPush])

        github.setLabel(1, CIGateConvention.fullSuiteLabel, on: false)
        #expect(github.suites.count == 3)
        #expect(github.prs[1]?.runs.dropLast().last?.state == .cancelled, "taking ci:full off cancels the suite")
    }

    @Test func aMergePutsTheOthersBehindOnlyOnAStrictRepo() throws {
        for strict in [true, false] {
            let github = SimulatedGitHub(settings: .init(strict: strict))
            Self.openGreen(github, 1, 2)
            try github.mergeNow(1)
            #expect(Self.state(github, 2) == (strict ? "BEHIND" : "CLEAN"))
        }
    }

    @Test func aCleanUpdateKeepsTheApprovalAndNewContentMakesItStale() throws {
        let github = SimulatedGitHub()
        Self.openGreen(github, 1, 2)
        try github.mergeNow(1)
        github.updateFromBase(2)
        let updated = try #require(github.record(2))
        #expect(updated.reviewDecision == "APPROVED")
        #expect(updated.approvedCommitOids == [updated.headRefOid])

        github.pushContent(2)
        let pushed = try #require(github.record(2))
        #expect(pushed.reviewDecision == "REVIEW_REQUIRED")
        #expect(pushed.approvedCommitOids != [pushed.headRefOid])
    }
}
