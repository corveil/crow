import Foundation
import Testing
@testable import CrowCore

/// crow#1812: a session's attention record. It rides on the session in
/// `store.json`, so a store written before it must still load, and a bad
/// record must never fail the store.
@Suite("Session attention record (crow#1812)")
struct SessionAttentionTests {
    private func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private let legacySession = """
        {"id":"8B0C3D2E-1111-4222-8333-944455556666","name":"w","status":"active",
         "createdAt":"2026-12-01T10:00:00Z","updatedAt":"2026-12-01T10:00:00Z"}
        """

    @Test("A session written before the record decodes with none")
    func legacySessionDecodes() throws {
        let session = try decoder().decode(Session.self, from: Data(legacySession.utf8))
        #expect(session.attention == nil)
    }

    @Test("A malformed record reads as none, and the session still decodes")
    func malformedRecordReadsAsNone() throws {
        let json = legacySession.replacingOccurrences(of: "\"status\":\"active\",", with: "\"status\":\"active\",\"attention\":42,")
        let session = try decoder().decode(Session.self, from: Data(json.utf8))
        #expect(session.attention == nil)
        #expect(session.name == "w")
    }

    @Test("A record with missing or wrong-typed fields keeps the rest")
    func partialRecord() throws {
        let json = #"{"messagesSteer":3,"answers":"two","waits":[4.5],"openAsks":{"r1":"2026-12-01T10:00:00Z"}}"#
        let record = try decoder().decode(SessionAttention.self, from: Data(json.utf8))
        #expect(record.messagesSteer == 3)
        #expect(record.answers == 0)
        #expect(record.waits == [4.5])
        #expect(record.openAsks.count == 1)
        #expect(record.kickoffAt == nil)
    }

    @Test("The record round-trips through the session")
    func roundTrip() throws {
        var record = SessionAttention(kickoffAt: Date(timeIntervalSince1970: 1_800_000_000))
        record.addTouch(.message(.steer), viaMCP: false, at: Date(timeIntervalSince1970: 1_800_000_100))
        record.openAsk("r1", at: Date(timeIntervalSince1970: 1_800_000_200))
        var session = Session(name: "w", agentRuntime: .sdk)
        session.attention = record
        let decoded = try decoder().decode(Session.self, from: encoder().encode(session))
        #expect(decoded.attention == record)
    }

    @Test("Touches count by kind; MCP touches are tallied apart; first and last are kept")
    func touchesByKind() {
        var record = SessionAttention()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        record.addTouch(.message(.start), viaMCP: false, at: t0)
        record.addTouch(.message(.steer), viaMCP: true, at: t0.addingTimeInterval(1))
        record.addTouch(.message(.queue), viaMCP: false, at: t0.addingTimeInterval(2))
        record.addTouch(.answer, viaMCP: false, at: t0.addingTimeInterval(3))
        record.addTouch(.approval, viaMCP: true, at: t0.addingTimeInterval(4))
        record.addTouch(.stop, viaMCP: false, at: t0.addingTimeInterval(5))
        record.addTouch(.quickAction, viaMCP: false, at: t0.addingTimeInterval(6))
        #expect(record.touches == 7)
        #expect(record.messages == 3)
        #expect(record.count(.answer) == 1 && record.count(.approval) == 1)
        #expect(record.count(.stop) == 1 && record.count(.quickAction) == 1)
        #expect(record.viaMCP == 2)
        #expect(record.firstTouchAt == t0)
        #expect(record.lastTouchAt == t0.addingTimeInterval(6))
        #expect(record.hasInputs)
        #expect(!record.isMeasured)
    }

    @Test("An ask opens once and adds its wait when it resolves; an unknown one is ignored")
    func asks() {
        var record = SessionAttention()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // #expect can't call a mutating method, so each result is bound first.
        let opened = record.openAsk("r1", at: t0)
        let reopened = record.openAsk("r1", at: t0.addingTimeInterval(5))
        let second = record.openAsk("r2", at: t0.addingTimeInterval(10))
        let resolved = record.resolveAsk("r1", at: t0.addingTimeInterval(30))
        let resolvedTwice = record.resolveAsk("r1", at: t0.addingTimeInterval(40))
        let unknown = record.resolveAsk("before-the-record", at: t0)
        #expect(opened)
        #expect(!reopened, "sent again while pending")
        #expect(second)
        #expect(resolved)
        #expect(!resolvedTwice, "resolved twice")
        #expect(!unknown)
        #expect(record.asksOpened == 2)
        #expect(record.asksResolved == 1)
        #expect(record.waitTotalSeconds == 30)
        #expect(record.waitLongestSeconds == 30)
        #expect(record.waits == [30])
        // r2 is still open: its wait so far counts in the live view.
        let now = t0.addingTimeInterval(100)
        #expect(record.openWaits(now: now) == [90])
        #expect(record.totalWaitSeconds(now: now) == 120)
        #expect(record.longestWaitSeconds(now: now) == 90)
    }

    @Test("Only the last waits are kept; the total and the longest count every one")
    func waitsAreCapped() {
        var record = SessionAttention()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<(SessionAttention.keptWaits + 5) {
            record.openAsk("r\(i)", at: t0)
            record.resolveAsk("r\(i)", at: t0.addingTimeInterval(Double(i + 1)))
        }
        #expect(record.waits.count == SessionAttention.keptWaits)
        #expect(record.waits.first == 6)
        #expect(record.asksResolved == SessionAttention.keptWaits + 5)
        #expect(record.waitLongestSeconds == Double(SessionAttention.keptWaits + 5))
    }

    @Test("Only the operator's and MCP inputs are touches")
    func sources() {
        #expect(AttentionSource.operator.isTouch)
        #expect(AttentionSource.mcp.isTouch)
        #expect(!AttentionSource.session.isTouch)
        #expect(!AttentionSource.automation.isTouch)
    }
}
