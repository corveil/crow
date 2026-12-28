import Foundation
import Testing
@testable import CrowEngine

/// The merge train in the merge pipeline simulator (crow#1978, crow#1983), past
/// the limits every scenario has in ``MergePipelineSimulatorTests``.
@Suite("MergeTrain in the merge pipeline simulator (crow#1978)", .serialized)
@MainActor
struct MergeTrainSimulatorTests {
    /// What the train says it costs is what it costs, or the comparison it
    /// makes in shadow means nothing.
    @Test func itPlansTheSuitesItStarts() async throws {
        for scenario in MergePipelineSimulatorTests.scenarios where !scenario.reviewerLabels {
            let simulation = try MergePipelineSimulation(scenario)
            _ = await simulation.run()
            let planned = simulation.crows.flatMap { MergeTrainComparison.all($0.train.log.rows, since: .distantPast) }
                .flatMap(\.prs).reduce(0) { $0 + $1.plannedSuites + $1.forcedSuites }
            #expect(planned == simulation.github.suites.count, "\(scenario.name): \(planned) suites planned")
            #expect(simulation.github.suites.count(where: \.held) == 0, "\(scenario.name): a suite on a held PR")
        }
    }

    @Test func aRepoThatNeedsNoUpToDateBranchesGetsNoUpdates() async throws {
        let loose = try #require(MergePipelineSimulatorTests.scenarios.last)
        let metrics = await (try MergePipelineSimulation(loose)).run()
        #expect(metrics.branchUpdatesPerMerge == 0)
        #expect(metrics.suitesPerMergedPR == 1)
    }

    /// `crow merge-train set`, in the middle of the afternoon, both ways: from
    /// then on only the other side writes, and every PR still merges.
    @Test(arguments: [true, false]) func turningItOnOrOffHandsTheRepoOver(on: Bool) async throws {
        for queue in [true, false] {
            let simulation = try MergePipelineSimulation(Scenario(
                name: "handed over", queue: queue, train: !on, prs: (1...6).map { SimulatedPR(number: $0) },
                limits: MergePipelineSimulatorTests.limits(merged: 6)))
            var before = 0
            simulation.schedule(minutes: 45) {
                before = simulation.github.writers.count
                for crow in simulation.crows { crow.trainActs = on }
            }
            let metrics = await simulation.run()
            #expect(metrics.merged == 6)
            #expect(metrics.refusedMerges == 0)
            let writers = simulation.github.writers.map { $0.writer == .train }
            #expect(before > 0 && writers.count > before)
            #expect(writers.prefix(before).allSatisfy { $0 != on })
            #expect(writers.dropFirst(before).allSatisfy { $0 == on })
        }
    }
}
