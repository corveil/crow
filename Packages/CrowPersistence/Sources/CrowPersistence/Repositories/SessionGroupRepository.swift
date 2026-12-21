import Foundation
import CrowCore

/// Repository for the web sidebar's session groups (crow#1826).
///
/// Goes through the injected `JSONStore`, never a throwaway instance, so a
/// write can't clobber sessions via the whole-file write race (#728). Every
/// caller reads and writes from the MainActor (`SessionGroupService`), so a
/// read-then-``save(_:)`` can't interleave with another one.
public struct SessionGroupRepository: Sendable {
    private let store: JSONStore

    public init(store: JSONStore) {
        self.store = store
    }

    /// The stored state; empty when the store has none.
    public func state() -> SessionGroupState {
        store.data.sessionGroups ?? SessionGroupState()
    }

    /// Write `state`, unless it is what the store already holds: an empty
    /// state over a store with none is no change either. Returns whether it
    /// wrote, so a reconcile on every poll writes nothing when nothing moved.
    @discardableResult
    public func save(_ state: SessionGroupState) -> Bool {
        let current = store.data.sessionGroups
        if current == state || (current == nil && state.isEmpty) { return false }
        store.mutate { $0.sessionGroups = state }
        return true
    }
}
