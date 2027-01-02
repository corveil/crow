import CrowIPC
@testable import CrowUpdate
import Foundation
import Testing

@Suite struct StateMergeTests {
    private func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }

    @Test func onlyTheMigrationIsTakenBack() throws {
        let merged = StateMerge.undo(
            current: try json(#"{"new":1,"kept":"edited","both":"edited","rows":[{"id":"2","x":9},{"id":"1","x":2,"n":1},{"id":"3","x":1}]}"#),
            migrated: try json(#"{"new":1,"kept":"same","both":"b","rows":[{"id":"1","x":2,"n":1},{"id":"2","x":2}]}"#),
            original: try json(#"{"old":1,"kept":"same","both":"a","rows":[{"id":"1","x":1},{"id":"2","x":1},{"id":"0","x":0}]}"#))
        // `both` was migrated and then edited: the edit stays. Row 0 was
        // removed by the migration, row 3 was added later.
        #expect(merged == (try json(#"{"old":1,"kept":"edited","both":"edited","rows":[{"id":"2","x":9},{"id":"1","x":1},{"id":"3","x":1},{"id":"0","x":0}]}"#)))
    }

    @Test func aDeletedRowStaysDeleted() throws {
        let merged = StateMerge.undo(
            current: try json(#"{"rows":[]}"#), migrated: try json(#"{"rows":[{"id":"1","x":2}],"v":2}"#),
            original: try json(#"{"rows":[{"id":"1","x":1}]}"#))
        #expect(merged == (try json(#"{"rows":[]}"#)))
    }

    @Test func noMigrationChangesNothing() throws {
        let same = try json(#"{"a":[1,2]}"#), now = try json(#"{"a":[3]}"#)
        #expect(StateMerge.undo(current: now, migrated: same, original: same) == now)
    }

    @Test func liveActivityIsNotTakenBack() throws {
        let merged = StateMerge.undo(
            current: try json(#"{"hookStates":{"a":2},"v":2}"#), migrated: try json(#"{"hookStates":{"a":2},"v":2}"#).adding(),
            original: try json(#"{"hookStates":{"a":1},"v":1}"#), skipping: ["hookStates"])
        #expect(merged?.objectValue?["hookStates"] == (try json(#"{"a":2}"#)))
        #expect(merged?.objectValue?["v"] == .int(1))
    }

    @Test func carryAddsOnlyWhatIsNew() throws {
        let carried = StateMerge.carry(
            current: try json(#"{"rows":[{"id":"1","x":2},{"id":"2","x":2}],"map":{"a":2,"b":2},"new":1}"#),
            into: try json(#"{"rows":[{"id":"1","x":1}],"map":{"a":1},"old":1}"#))
        #expect(carried == (try json(#"{"rows":[{"id":"1","x":1},{"id":"2","x":2}],"map":{"a":1,"b":2},"old":1}"#)))
    }
}

private extension JSONValue {
    /// So `current` and `migrated` differ as a whole.
    func adding() -> JSONValue {
        guard case .object(var object) = self else { return self }
        object["other"] = .bool(true)
        return .object(object)
    }
}
