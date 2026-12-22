import Foundation
import Testing
@testable import CrowCore

/// crow#1829: the `skills.catchUp` trial flag behind the web UI's Catch up.
@Suite("Catch up: trial flag (crow#1829)")
struct CatchUpFlagTests {

    @Test func theFlagIsRegisteredGlobalWithAnOwnerAndTheTicketsMetric() {
        let spec = ExperimentSpec.skillsCatchUp
        #expect(ExperimentRegistry.spec("skills.catchUp") == spec)
        #expect(ExperimentRegistry.all.contains(spec))
        #expect(spec.scope == .global)
        #expect(spec.issue == 1829)
        #expect(spec.owner == "dhilgaertner")
        #expect(spec.metric.contains("propose DROP"))
        #expect(spec.metric.contains("wrong drops"))
        #expect(ExperimentRegistry.problems(in: [spec]).isEmpty)
    }

    @Test func itIsOffUntilATrialStartsAndThenRunsForAWeek() throws {
        var config = AppConfig()
        #expect(!ExperimentFlags.isOn(.skillsCatchUp, in: config))
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        try ExperimentFlags.startTrial(.skillsCatchUp, now: start, in: &config)
        #expect(ExperimentFlags.isOn(.skillsCatchUp, in: config))
        let state = try #require(config.experiments["skills.catchUp"])
        #expect(state.startedAt == start)
        #expect(state.expiresAt == start.addingTimeInterval(7 * 86400))
    }
}
