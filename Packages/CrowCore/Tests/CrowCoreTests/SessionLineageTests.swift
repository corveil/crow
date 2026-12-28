import Foundation
import Testing
@testable import CrowCore

/// Which session spawned which (crow#1820): the stored field, the one rule that
/// decides a parent, and the upload hints.
@Suite("Session lineage (crow#1820)")
struct SessionLineageTests {
    let parent = Session(name: "Manager 2", kind: .manager)
    let other = Session(name: "work")

    // MARK: The parent rule

    @Test func theCallerIsTheParentWhenItExists() {
        #expect(SessionLineage.parent(of: parent.id, sessions: [other, parent]) == parent.id)
    }

    @Test func anUnknownOrMissingCallerRecordsNone() {
        #expect(SessionLineage.parent(of: UUID(), sessions: [parent]) == nil)
        #expect(SessionLineage.parent(of: nil, sessions: [parent]) == nil)
    }

    @Test func aCallerThatIsNotAUUIDReadsAsNone() {
        let id = UUID()
        #expect(SessionLineage.callerID(id.uuidString) == id)
        #expect(SessionLineage.callerID(" \(id.uuidString) ") == id)
        #expect(SessionLineage.callerID(id.uuidString.lowercased()) == id)
        for raw in [nil, "", "  ", "not-a-uuid", "$CROW_SESSION_ID"] {
            #expect(SessionLineage.callerID(raw) == nil)
        }
    }

    // MARK: The stored field

    @Test func aSessionWrittenBeforeLineageDecodesWithNoParent() throws {
        let json = #"{"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0}"#
        #expect(try JSONDecoder().decode(Session.self, from: Data(json.utf8)).parentSessionID == nil)
    }

    @Test func aWrongTypedParentDecodesAsNone() throws {
        for value in [#""not-a-uuid""#, "42", "true", "{}"] {
            let json = #"{"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0,"parentSessionID":"#
                + value + "}"
            #expect(try JSONDecoder().decode(Session.self, from: Data(json.utf8)).parentSessionID == nil, "\(value)")
        }
    }

    @Test func theParentSurvivesTheStore() throws {
        let child = Session(name: "child", parentSessionID: parent.id)
        let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(child))
        #expect(decoded.parentSessionID == parent.id)
        // No parent writes no key, so a store stays as it was for every older session.
        let plain = String(decoding: try JSONEncoder().encode(other), as: UTF8.self)
        #expect(!plain.contains("parentSessionID"))
    }

    // MARK: The family once a session is deleted (crow#2032)

    /// `count` sessions, each started by the one before.
    private func chain(_ count: Int) -> [Session] {
        (0..<count).reduce(into: []) { $0.append(Session(name: "s\($1)", parentSessionID: $0.last?.id)) }
    }

    @Test func aDeletedSessionsChildrenGoOnFromTheNextOneUp() {
        let chain = chain(3)
        var sessions = chain
        SessionLineage.remove(chain[1].id, from: &sessions)
        #expect(sessions.map(\.id) == [chain[0].id, chain[2].id])
        #expect(sessions[1].nestingParentID == chain[0].id)
        #expect(sessions[1].parentSessionID == chain[1].id, "who started it doesn't change")
        #expect(sessions[1].updatedAt == chain[2].updatedAt, "nor its retention clock")
        #expect(sessions[0].familyParentID == nil)
    }

    @Test func severalDeletedInARowKeepTheFamilyInAnyOrder() {
        for order in [[1, 2, 3], [3, 2, 1], [2, 1, 3], [2, 3, 1], [1, 3, 2], [3, 1, 2]] {
            let chain = chain(5)
            var sessions = chain
            for index in order { SessionLineage.remove(chain[index].id, from: &sessions) }
            #expect(sessions.last?.nestingParentID == chain[0].id, "\(order)")
        }
    }

    @Test func withNothingLeftAboveItASessionNamesNoFamily() {
        let chain = chain(3)
        var sessions = chain
        SessionLineage.remove(chain[1].id, from: &sessions)
        SessionLineage.remove(chain[0].id, from: &sessions)
        #expect(sessions.map(\.familyParentID) == [nil])
        // A parent that was gone before families were kept isn't carried on.
        let orphan = Session(name: "orphan", parentSessionID: UUID())
        sessions = [orphan, Session(name: "child", parentSessionID: orphan.id)]
        SessionLineage.remove(orphan.id, from: &sessions)
        #expect(sessions.map(\.familyParentID) == [nil])
    }

    @Test func anUnknownIDOrALoopChangesNothingElse() {
        var sessions = chain(3)
        let before = sessions.map(\.familyParentID)
        SessionLineage.remove(UUID(), from: &sessions)
        #expect(sessions.count == 3 && sessions.map(\.familyParentID) == before)
        let (a, b) = (UUID(), UUID())
        var loop = [Session(id: a, name: "a", parentSessionID: b), Session(id: b, name: "b", parentSessionID: a)]
        SessionLineage.remove(b, from: &loop)
        #expect(loop.map(\.familyParentID) == [nil], "never its own parent")
    }

    /// Child notices, the spawn cap and a parent's hold read the parent alone.
    @Test func aFamilyLinkDoesNotMakeASpawnedChildOfAnyoneElse() {
        let moved = Session(name: "c", familyParentID: UUID(), notifyParent: true)
        #expect(!moved.notifiesParent && !moved.isSpawnedChild)
    }

    @Test func theFamilyLinkSurvivesTheStoreAndReadsTolerantly() throws {
        let child = Session(name: "child", parentSessionID: parent.id, familyParentID: other.id)
        #expect(try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(child)).familyParentID == other.id)
        let plain = String(decoding: try JSONEncoder().encode(other), as: UTF8.self)
        #expect(!plain.contains("familyParentID"))
        for value in ["", #","familyParentID":"nope""#, #","familyParentID":42"#, #","familyParentID":null"#] {
            let json = #"{"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0"#
                + value + "}"
            #expect(try JSONDecoder().decode(Session.self, from: Data(json.utf8)).familyParentID == nil, "\(value)")
        }
    }

    // MARK: Upload hints

    private let transcript = NormalizedTranscript(
        data: Data("{\"a\":1}\n".utf8), eventCount: 1, toolCallCount: 0, truncated: false)

    private func query(_ metadata: LogSyncSessionMetadata) throws -> [String: String?] {
        let request = try #require(TranscriptUploader.makeRequest(
            baseURL: "https://api.example.com", apiKey: "sk-citadel-TESTTESTTEST",
            sessionUID: "conversation-1", harness: .claude, kind: .sessionTranscript, format: .jsonl,
            transcript: transcript, metadata: metadata, agentSessionID: "conversation-1"))
        let items = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value) })
    }

    @Test func theHintsGoOnTheUploadWhenSet() throws {
        let child = Session(name: "child", parentSessionID: parent.id)
        let base = LogSyncSessionMetadata(name: "child", status: "active", agentKind: "claude-code", repo: "o/r")
        let items = try query(base.withLineage(of: child))
        #expect(items["crow_session_id"] == child.id.uuidString)
        #expect(items["parent_session_id"] == parent.id.uuidString)
        // The hints already sent are unchanged.
        #expect(items["name"] == "child")
        #expect(items["status"] == "active")
        #expect(items["agent_kind"] == "claude-code")
        #expect(items["repo"] == "o/r")
        #expect(items["agent_session_id"] == "conversation-1")
    }

    @Test func aSessionWithNoParentSendsOnlyItsOwnID() throws {
        let items = try query(LogSyncSessionMetadata(name: "w").withLineage(of: other))
        #expect(items["crow_session_id"] == other.id.uuidString)
        #expect(items["parent_session_id"] == nil)
    }
}
