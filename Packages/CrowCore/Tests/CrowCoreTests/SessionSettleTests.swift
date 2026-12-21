import Foundation
import Testing
@testable import CrowCore

/// crow#1827: a session can be settled (done for now) without ending it.
/// Settled lives beside `status`, in `Session.settledAt`, `unsettledAt` and
/// `autoSettleDisabled`, and survives a crowd restart.
@Suite("Settled sessions (crow#1827)")
struct SessionSettleTests {
    let at = Date(timeIntervalSince1970: 1_797_000_000)

    @Test func settleIsRegisteredAsAGlobalTrialOffByDefault() throws {
        let spec = try #require(ExperimentRegistry.spec("threads.settle"))
        #expect(spec == .threadsSettle)
        #expect(spec.scope == .global)
        #expect(spec.issue == 1827)
        #expect(!spec.metric.isEmpty)
        #expect(ExperimentRegistry.all.contains(.threadsSettle))
        #expect(!ExperimentFlags.isOn(.threadsSettle, session: nil, in: AppConfig()), "off by default")
        var config = AppConfig()
        config.experiments["threads.settle"] = ExperimentState(enabled: true)
        #expect(ExperimentFlags.isOn(.threadsSettle, session: nil, in: config))
    }

    @Test func settleFieldsRoundTrip() throws {
        var session = Session(name: "settled")
        session.settledAt = at
        session.unsettledAt = at.addingTimeInterval(-60)
        session.autoSettleDisabled = true
        let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        #expect(decoded.settledAt == at)
        #expect(decoded.unsettledAt == at.addingTimeInterval(-60))
        #expect(decoded.autoSettleDisabled)
        #expect(decoded.status == .active, "settling never changes the status")
    }

    @Test func oldAndWrongTypedStoresReadAsNotSettled() throws {
        let legacy = #"{"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0}"#
        let old = try JSONDecoder().decode(Session.self, from: Data(legacy.utf8))
        #expect(old.settledAt == nil)
        #expect(old.unsettledAt == nil)
        #expect(!old.autoSettleDisabled)

        let wrong = #"{"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0,"settledAt":"soon","unsettledAt":[1],"autoSettleDisabled":"yes"}"#
        let bad = try JSONDecoder().decode(Session.self, from: Data(wrong.utf8))
        #expect(bad.settledAt == nil)
        #expect(bad.unsettledAt == nil)
        #expect(!bad.autoSettleDisabled)
    }

    @Test func onlyAnOpenNonPrimarySessionReadsAsSettled() {
        var session = Session(name: "work")
        #expect(!session.isSettled)
        session.settledAt = at
        for status in [SessionStatus.active, .paused, .inReview] {
            session.status = status
            #expect(session.isSettled, "\(status)")
        }
        for status in [SessionStatus.completed, .archived] {
            session.status = status
            #expect(!session.isSettled, "\(status) keeps its own section")
        }
        var manager = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager)
        manager.settledAt = at
        #expect(!manager.isSettled, "the primary Manager is never settled")
    }
}
