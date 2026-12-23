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

    // MARK: - Child notices (crow#1831)

    @Test func childNoticesDefaultToTenMinutesAndRoundTrip() throws {
        #expect(ConfigDefaults().childNoticeMinutes == 10)
        let empty = try JSONDecoder().decode(ConfigDefaults.self, from: Data("{}".utf8))
        #expect(empty.childNoticeMinutes == 10)
        let defaults = ConfigDefaults(childNoticeMinutes: 45)
        let decoded = try JSONDecoder().decode(ConfigDefaults.self, from: JSONEncoder().encode(defaults))
        #expect(decoded.childNoticeMinutes == 45)
    }

    @Test(arguments: ["0", "1441", "-1", "\"often\"", "null"])
    func aBadNoticeIntervalReadsAsTheDefault(raw: String) throws {
        let decoded = try JSONDecoder().decode(
            ConfigDefaults.self, from: Data("{\"childNoticeMinutes\": \(raw)}".utf8))
        #expect(decoded.childNoticeMinutes == ConfigDefaults.defaultChildNoticeMinutes)
        #expect(ConfigDefaults(childNoticeMinutes: 0).childNoticeMinutes == ConfigDefaults.defaultChildNoticeMinutes)
    }

    @Test func onlyAChildSpawnChildStartedWithNoticesOnNotifiesItsParent() throws {
        let parent = UUID()
        #expect(Session(name: "c", parentSessionID: parent, notifyParent: true).notifiesParent)
        #expect(!Session(name: "c", parentSessionID: parent, notifyParent: false).notifiesParent)
        #expect(!Session(name: "c", parentSessionID: parent).notifiesParent, "lineage only")
        #expect(!Session(name: "c", notifyParent: true).notifiesParent, "no parent")

        let child = Session(name: "c", parentSessionID: parent, notifyParent: false)
        let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(child))
        #expect(decoded.notifyParent == false)
        // A store written before crow#1831 has no key: nil, so no notices.
        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(child)) as? [String: Any])
        object.removeValue(forKey: "notifyParent")
        let old = try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.notifyParent == nil)
        #expect(!old.notifiesParent)
    }
}
