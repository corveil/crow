import Foundation
import Testing
@testable import CrowCore

/// crow#1818: crowd parks an open SDK session's idle runner and records it as
/// `Session.agentParkedAt`, which survives a crowd restart.
@Suite("Parked SDK sessions (crow#1818)")
struct SessionAgentParkedTests {
    let at = Date(timeIntervalSince1970: 1_797_000_000)

    @Test func theParkIsRegisteredAsAGlobalTrial() throws {
        let spec = try #require(ExperimentRegistry.spec("threads.idlePark"))
        #expect(spec == .threadsIdlePark)
        #expect(spec.scope == .global)
        #expect(spec.issue == 1818)
        #expect(ExperimentRegistry.all.contains(.threadsIdlePark))
        #expect(!ExperimentFlags.isOn(.threadsIdlePark, session: nil, in: AppConfig()), "off by default")
    }

    @Test func agentParkedAtRoundTripsAndOldStoresReadNil() throws {
        var session = Session(name: "sdk", agentRuntime: .sdk)
        session.agentParkedAt = at
        let encoder = JSONEncoder()
        let decoded = try JSONDecoder().decode(Session.self, from: encoder.encode(session))
        #expect(decoded.agentParkedAt == at)

        let legacy = #"{"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0}"#
        #expect(try JSONDecoder().decode(Session.self, from: Data(legacy.utf8)).agentParkedAt == nil)
        let wrong = #"{"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0,"agentParkedAt":"soon"}"#
        #expect(try JSONDecoder().decode(Session.self, from: Data(wrong.utf8)).agentParkedAt == nil)
    }

    @Test func onlyAnOpenSDKSessionReadsAsParked() {
        var session = Session(name: "sdk", agentRuntime: .sdk)
        #expect(!session.isAgentParked)
        session.agentParkedAt = at
        for status in [SessionStatus.active, .paused, .inReview] {
            session.status = status
            #expect(session.isAgentParked, "\(status)")
        }
        for status in [SessionStatus.completed, .archived] {
            session.status = status
            #expect(!session.isAgentParked, "\(status) keeps its own rule")
        }
        session.status = .active
        session.agentRuntime = .terminal
        #expect(!session.isAgentParked, "terminal sessions are never parked")
    }
}
