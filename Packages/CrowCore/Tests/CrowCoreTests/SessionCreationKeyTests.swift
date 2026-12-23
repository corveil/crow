import Foundation
import Testing
@testable import CrowCore

/// crow#1935: the stored `new-session` request key.
@Suite("Session creation key (crow#1935)")
struct SessionCreationKeyTests {
    @Test func roundTripsAndReadsTolerantly() throws {
        let key = UUID()
        let data = try JSONEncoder().encode(Session(name: "x", creationKey: key))
        #expect(try JSONDecoder().decode(Session.self, from: data).creationKey == key)

        var row = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        for value in [nil, 7, "not-a-uuid"] as [Any?] {
            row["creationKey"] = value
            let read = try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: row))
            #expect(read.creationKey == nil)
            #expect(read.name == "x")
        }
    }
}
