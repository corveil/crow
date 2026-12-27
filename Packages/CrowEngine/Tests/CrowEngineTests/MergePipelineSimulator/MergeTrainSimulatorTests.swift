import Foundation
import Testing
@testable import CrowEngine

/// The merge train's own code, in charge of every afternoon the simulator
/// knows (crow#1978). In shadow it takes no step, so this is where its steps
/// are judged before part 2 (crow#1983) lets it act.
@Suite("MergeTrain in the merge pipeline simulator (crow#1978)", .serialized)
@MainActor
struct MergeTrainSimulatorTests {
    /// The ticket's limits: 1.5 suites per merged PR, none on a held PR, and
    /// no merge the gate refuses. Every PR that may merge has to.
    static func limits(merged: Int) -> PipelineMetrics {
        MergePipelineSimulatorTests.limits(merged: merged, suites: 1.5, updates: 1, wait: 60)
    }

    static let scenarios: [Scenario] = (MergePipelineSimulatorTests.scenarios + [
        Scenario(
            name: "branches needn't be up to date", settings: .init(strict: false),
            prs: (1...8).map { SimulatedPR(number: $0) }, limits: limits(merged: 8)),
    ]).map {
        var scenario = $0
        scenario.train = true
        scenario.limits = limits(merged: $0.limits.merged)
        return scenario
    }

    @Test func theTrainStaysWithinItsLimitsInEveryScenario() async throws {
        var rows: [(name: String, metrics: PipelineMetrics, limits: PipelineMetrics)] = []
        for scenario in Self.scenarios {
            let simulation = try MergePipelineSimulation(scenario)
            let metrics = await simulation.run()
            rows.append((scenario.name, metrics, scenario.limits))
            let over = metrics.violations(of: scenario.limits)
            #expect(over.isEmpty, "\(scenario.name) is past its limit: \(over.joined(separator: "; "))")
            let held = simulation.github.suites.count(where: \.held)
            #expect(held == 0, "\(scenario.name): \(held) suites on held PRs")
            // What it says it costs is what it costs, or the comparison in
            // shadow means nothing.
            let planned = simulation.crows.flatMap { MergeTrainComparison.all($0.train.log.rows, since: .distantPast) }
                .flatMap(\.prs).reduce(0) { $0 + $1.plannedSuites + $1.forcedSuites }
            #expect(planned == simulation.github.suites.count, "\(scenario.name): \(planned) suites planned")
        }
        print("Merge train, each number with its limit:\n" + PipelineMetrics.table(rows))
    }

    @Test func aRepoThatNeedsNoUpToDateBranchesGetsNoUpdates() async throws {
        let loose = try #require(Self.scenarios.last)
        let simulation = try MergePipelineSimulation(loose)
        let metrics = await simulation.run()
        #expect(metrics.branchUpdatesPerMerge == 0)
        #expect(metrics.suitesPerMergedPR == 1)
    }
}
