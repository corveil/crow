import CrowCore
import Foundation
import Testing
@testable import CrowEngine

/// The merge pipeline, simulated (crow#1974): the real auto-merge watcher,
/// auto-rebase and re-request watchers and CI queue controller against one fake GitHub, over
/// invented afternoons. Fails when a policy change makes them start more CI,
/// wait longer, or merge what the merge gate would refuse.
///
///     bash scripts/swift-pkg.sh test CrowEngine --filter MergePipelineSimulator
///
/// Limits are what the code does today. A change that improves a number
/// lowers its limit in the same PR; `refusedMerges` stays 0.
@Suite("Merge pipeline simulator (crow#1974)", .serialized)
@MainActor
struct MergePipelineSimulatorTests {
    static func limits(
        merged: Int, suites: Double, unasked: Int = 0, label: Int = 0, updates: Double, wait: Double
    ) -> PipelineMetrics {
        PipelineMetrics(
            merged: merged, suitesPerMergedPR: suites, unaskedSuitesOnHeldPRs: unasked, unrelatedLabelSuites: label,
            branchUpdatesPerMerge: updates, medianWait: wait, refusedMerges: 0)
    }

    static let scenarios: [Scenario] = [
        // The reviewer's approval adds `ci:full` and the queue takes it off,
        // while Crow says each review is running.
        Scenario(
            name: "label fight: reviewer and queue", showsReviewing: true,
            prs: [
                SimulatedPR(number: 1), SimulatedPR(number: 2, opens: 4, brokenContent: [1]),
                SimulatedPR(number: 3, opens: 8, pushes: [30]), SimulatedPR(number: 4, opens: 12),
            ],
            limits: limits(merged: 4, suites: 2.25, updates: 1.5, wait: 67.25)),
        Scenario(
            name: "PR on Hold beside five merges", showsReviewing: true,
            prs: [SimulatedPR(number: 1, setting: .hold)]
                + (2...6).map { SimulatedPR(number: $0, opens: ($0 - 1) * 20) },
            limits: limits(merged: 5, suites: 1.2, updates: 0.8, wait: 12.75)),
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
            limits: limits(merged: 3, suites: 2, updates: 1, wait: 39)),
        Scenario(
            name: "eight PRs at once, queue off", queue: false,
            prs: (1...8).map { SimulatedPR(number: $0) },
            limits: limits(merged: 8, suites: 4.5, updates: 3.5, wait: 61.63)),
        Scenario(
            name: "eight PRs at once, queue on",
            prs: (1...8).map { SimulatedPR(number: $0) },
            limits: limits(merged: 8, suites: 1.88, updates: 3.25, wait: 59.13)),
        Scenario(
            name: "two Crows, a queue each",
            prs: (1...6).map { SimulatedPR(number: $0, crow: $0 % 2, opens: $0 * 2) },
            limits: limits(merged: 6, suites: 2.17, updates: 2.34, wait: 42)),
        // Approved with `ci:full` first, Ship chosen later: one PR's suite has
        // passed by then, the other's is still running.
        Scenario(
            name: "Ship chosen after ci:full",
            prs: [
                SimulatedPR(number: 1, setting: .ask, ships: 40),
                SimulatedPR(number: 2, opens: 60, setting: .ask, ships: 80),
            ],
            limits: limits(merged: 2, suites: 1, updates: 0, wait: 18.75)),
    ]

    @Test func theScenariosStayWithinTheirLimits() async throws {
        var rows: [(name: String, metrics: PipelineMetrics, limits: PipelineMetrics)] = []
        var kept: [[String: Any]] = []
        for scenario in Self.scenarios {
            let metrics = try await MergePipelineSimulation(scenario).run()
            rows.append((scenario.name, metrics, scenario.limits))
            let over = metrics.violations(of: scenario.limits)
            kept.append(["name": scenario.name, "passed": over.isEmpty])
            #expect(over.isEmpty, "\(scenario.name) is past its limit: \(over.joined(separator: "; "))")
        }
        // For the Scorecard (crow#1982), only when evals/run-simulator.sh asks.
        if let path = ProcessInfo.processInfo.environment["CROW_SIMULATOR_RESULT"], !path.isEmpty {
            try JSONSerialization.data(withJSONObject: ["cases": kept]).write(to: URL(fileURLWithPath: path))
        }
        print("Merge pipeline simulator, each number with its limit:\n" + PipelineMetrics.table(rows))
    }

    @Test func theSameScenarioGivesTheSameNumbers() async throws {
        let fanOut = try #require(Self.scenarios.first { !$0.queue })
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
