import Foundation
import Testing
@testable import CrowCore

/// crow#2037: the crash limit stopped a session that stays on the SDK runtime,
/// recorded as `Session.agentCrashStoppedAt`, which survives a crowd restart.
@Suite("Crash-stopped SDK sessions (crow#2037)")
struct SessionAgentCrashStoppedTests {
    let at = Date(timeIntervalSince1970: 1_797_000_000)

    @Test func roundTripsAndOldStoresReadNil() throws {
        var session = Session(name: "sdk", agentRuntime: .sdk)
        session.agentCrashStoppedAt = at
        let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        #expect(decoded.agentCrashStoppedAt == at)
        #expect(decoded.isAgentCrashStopped)

        let row = #"{"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0"#
        for json in [row + "}", row + #","agentCrashStoppedAt":"yesterday"}"#] {
            #expect(try JSONDecoder().decode(Session.self, from: Data(json.utf8)).agentCrashStoppedAt == nil)
        }
    }

    @Test func holdsInAnyStatusButOnlyOnTheSDK() {
        var session = Session(name: "sdk", agentRuntime: .sdk)
        #expect(!session.isAgentCrashStopped)
        session.agentCrashStoppedAt = at
        for status in SessionStatus.allCases {
            session.status = status
            #expect(session.isAgentCrashStopped, "\(status)")
        }
        session.agentRuntime = .terminal
        #expect(!session.isAgentCrashStopped)
    }
}
