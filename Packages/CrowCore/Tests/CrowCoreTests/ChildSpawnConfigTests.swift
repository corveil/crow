import Foundation
import Testing
@testable import CrowCore

/// crow#1823: `defaults.maxLiveChildren`, how many live children one session
/// may have through `spawn-child`, and the `threads.children` flag.
@Suite("Spawn child: config (crow#1823)")
struct ChildSpawnConfigTests {

    @Test func theCapDefaultsToFive() throws {
        #expect(ConfigDefaults().maxLiveChildren == 5)
        let decoded = try JSONDecoder().decode(ConfigDefaults.self, from: Data("{}".utf8))
        #expect(decoded.maxLiveChildren == 5)
    }

    @Test func theCapRoundTrips() throws {
        let defaults = ConfigDefaults(maxLiveChildren: 12)
        let decoded = try JSONDecoder().decode(ConfigDefaults.self, from: JSONEncoder().encode(defaults))
        #expect(decoded.maxLiveChildren == 12)
    }

    @Test(arguments: ["0", "51", "-3", "\"many\"", "null"])
    func aBadCapReadsAsTheDefault(raw: String) throws {
        let decoded = try JSONDecoder().decode(
            ConfigDefaults.self, from: Data("{\"maxLiveChildren\": \(raw)}".utf8))
        #expect(decoded.maxLiveChildren == ConfigDefaults.defaultMaxLiveChildren)
        #expect(ConfigDefaults(maxLiveChildren: 0).maxLiveChildren == ConfigDefaults.defaultMaxLiveChildren)
    }

    @Test func theFlagIsRegisteredAndOffUntilATrialStarts() throws {
        #expect(ExperimentRegistry.spec("threads.children") == .threadsChildren)
        #expect(ExperimentSpec.threadsChildren.scope == .global)
        #expect(ExperimentSpec.threadsChildren.issue == 1823)
        var config = AppConfig()
        #expect(!ExperimentFlags.isOn(.threadsChildren, in: config))
        try ExperimentFlags.startTrial(.threadsChildren, now: Date(), in: &config)
        #expect(ExperimentFlags.isOn(.threadsChildren, in: config))
    }
}
