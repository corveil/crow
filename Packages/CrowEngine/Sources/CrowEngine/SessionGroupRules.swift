import CrowCore
import Foundation

/// What the group rules need to know about one session (crow#1826).
public struct SessionGroupCandidate: Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let kind: SessionKind
    public let isPrimaryManager: Bool
    public let createdAt: Date
    /// The session that spawned it (crow#1820), as recorded.
    public let parentSessionID: UUID?
    /// The epic on its ticket (`AssignedIssue.parentKey`), and the epic's title.
    public let epicKey: String?
    public let epicName: String?

    public init(
        id: UUID, name: String, kind: SessionKind, isPrimaryManager: Bool = false, createdAt: Date,
        parentSessionID: UUID? = nil, epicKey: String? = nil, epicName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.isPrimaryManager = isPrimaryManager
        self.createdAt = createdAt
        self.parentSessionID = parentSessionID
        let key = epicKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.epicKey = (key?.isEmpty == false) ? key : nil
        self.epicName = epicName
    }

    /// `session`, with the epic from its board issue when it has one.
    public init(session: Session, issue: AssignedIssue?) {
        self.init(
            id: session.id, name: session.name, kind: session.kind,
            isPrimaryManager: session.id == AppState.managerSessionID,
            createdAt: session.createdAt, parentSessionID: session.parentSessionID,
            epicKey: issue?.parentKey, epicName: issue?.parentSummary)
    }
}

/// Why a group change was refused (crow#1826).
public enum SessionGroupError: Error, LocalizedError, Equatable {
    case badName
    case unknownGroup(UUID)
    case unknownSession(UUID)
    case manager(UUID)
    case noSessions

    public var errorDescription: String? {
        switch self {
        case .badName:
            return "A group name must be 1 to \(SessionGroup.maxNameLength) characters with no control characters"
        case .unknownGroup(let id):
            return "No group \(id.uuidString) (crow group list)"
        case .unknownSession(let id):
            return "No session \(id.uuidString)"
        case .manager(let id):
            return "Session \(id.uuidString) is a Manager: Managers aren't grouped, they keep their place among the Managers"
        case .noSessions:
            return "Name at least one session"
        }
    }
}

/// The sidebar's session groups (crow#1826): the join rules crowd applies, and
/// the changes the operator makes by hand. Pure: each takes the stored
/// ``SessionGroupState`` and the sessions as they are, and returns the next
/// state. `SessionGroupService` binds them to the store.
///
/// **Joining.** A session with no membership record is placed by the first
/// rule it qualifies for, once, and then has a record, so no rule ever moves it
/// again:
///
/// 1. **Parent.** A session whose recorded parent (`parentSessionID`,
///    crow#1820) still exists joins its parent's group: the group the parent
///    is in, else the group already made for that parent, else a new group
///    named after the parent. A work parent with no record joins that new group
///    too; a Manager parent keeps its place among the Managers. The primary
///    Manager doesn't count as a parent: most work starts there, and one group
///    of everything it spawned would be the flat list again. Its sessions go on
///    to the epic rule.
/// 2. **Epic.** A session whose ticket has an epic (`parentKey`) joins that
///    epic's group, made and named after the epic if needed. A cascade's coders
///    group under their epic even when no parent was recorded. A group named
///    after the key (no title yet) takes the epic's title once one arrives.
///
/// A session the operator moved out of a group, or whose group the operator
/// deleted, has a record with no group, so it stays out. Deleting a parent or
/// epic group ungroups the sessions in it, and stops nothing else: a later
/// session with that parent or epic makes a new one. Managers are never
/// placed.
public enum SessionGroupRules {

    // MARK: Reconcile

    /// Prune, then (when `joins` is on) place every session that qualifies.
    ///
    /// Prunes the records of sessions that no longer exist (and any a Manager
    /// somehow has), and the `parent` and `epic` groups left with no members.
    /// Groups the operator made stay, empty or not. `joins` is whether the
    /// `threads.groups` trial flag is on: off, nothing is placed, and the groups
    /// and records there are are kept.
    public static func reconcile(
        _ state: SessionGroupState,
        sessions: [SessionGroupCandidate],
        joins: Bool,
        now: Date = Date(),
        newID: () -> UUID = { UUID() }
    ) -> SessionGroupState {
        var next = state
        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        next.members = next.members.filter { id, _ in
            guard let session = byID[id] else { return false }
            return session.kind != .manager
        }
        let groupIDs = Set(next.groups.map(\.id))
        for (id, membership) in next.members {
            if let groupID = membership.groupID, !groupIDs.contains(groupID) {
                next.members[id]?.groupID = nil
            }
        }

        if joins {
            // Oldest first, so a parent is placed before the sessions it spawned.
            let ordered = sessions.enumerated().sorted {
                $0.element.createdAt == $1.element.createdAt
                    ? $0.offset < $1.offset : $0.element.createdAt < $1.element.createdAt
            }.map(\.element)
            for session in ordered where session.kind != .manager && next.members[session.id] == nil {
                if let parentID = session.parentSessionID, let parent = byID[parentID], !parent.isPrimaryManager {
                    let groupID = parentGroup(for: parent, in: &next, now: now, newID: newID)
                    if parent.kind == .work, next.members[parent.id] == nil {
                        next.members[parent.id] = SessionGroupMembership(groupID: groupID, placedBy: .parent)
                    }
                    next.members[session.id] = SessionGroupMembership(groupID: groupID, placedBy: .parent)
                } else if let epicKey = session.epicKey {
                    let groupID = epicGroup(key: epicKey, name: session.epicName, in: &next, now: now, newID: newID)
                    next.members[session.id] = SessionGroupMembership(groupID: groupID, placedBy: .epic)
                }
            }
            nameEpicGroups(in: &next, sessions: sessions)
        }

        let used = Set(next.members.values.compactMap(\.groupID))
        next.groups.removeAll { $0.origin != .manual && !used.contains($0.id) }
        return next
    }

    /// The group a child of `parent` joins, made when there is none.
    private static func parentGroup(
        for parent: SessionGroupCandidate, in state: inout SessionGroupState, now: Date, newID: () -> UUID
    ) -> UUID {
        if let groupID = state.groupID(for: parent.id) { return groupID }
        if let made = state.groups.first(where: { $0.origin == .parent && $0.parentSessionID == parent.id }) {
            return made.id
        }
        let group = SessionGroup(
            id: newID(), name: SessionGroup.derivedName(parent.name, fallback: "Session"),
            origin: .parent, parentSessionID: parent.id, createdAt: now)
        state.groups.append(group)
        return group.id
    }

    /// An epic group made before the epic's title was known is named after
    /// its key. Once a session with that epic brings the title, the group
    /// takes it. A group the operator renamed no longer carries the key as its
    /// name, so it keeps theirs.
    private static func nameEpicGroups(in state: inout SessionGroupState, sessions: [SessionGroupCandidate]) {
        for index in state.groups.indices where state.groups[index].origin == .epic {
            guard let key = state.groups[index].epicKey,
                  state.groups[index].name == SessionGroup.derivedName(nil, fallback: key)
            else { continue }
            for session in sessions where session.epicKey == key {
                let name = SessionGroup.derivedName(session.epicName, fallback: key)
                if name != state.groups[index].name {
                    state.groups[index].name = name
                    break
                }
            }
        }
    }

    /// The group for the epic `key`, made when there is none.
    private static func epicGroup(
        key: String, name: String?, in state: inout SessionGroupState, now: Date, newID: () -> UUID
    ) -> UUID {
        if let made = state.groups.first(where: { $0.origin == .epic && $0.epicKey == key }) {
            return made.id
        }
        let group = SessionGroup(
            id: newID(), name: SessionGroup.derivedName(name, fallback: key),
            origin: .epic, epicKey: key, createdAt: now)
        state.groups.append(group)
        return group.id
    }

    // MARK: By hand

    /// Make an empty group the operator named.
    @discardableResult
    public static func create(
        name: String, in state: inout SessionGroupState, now: Date = Date(), id: UUID = UUID()
    ) throws -> SessionGroup {
        guard let name = SessionGroup.validName(name) else { throw SessionGroupError.badName }
        let group = SessionGroup(id: id, name: name, origin: .manual, createdAt: now)
        state.groups.append(group)
        return group
    }

    /// Rename any group, whatever made it. It keeps its origin, so a renamed
    /// epic group is still the one that epic's sessions join.
    @discardableResult
    public static func rename(_ groupID: UUID, to name: String, in state: inout SessionGroupState) throws -> SessionGroup {
        guard let name = SessionGroup.validName(name) else { throw SessionGroupError.badName }
        guard let index = state.groups.firstIndex(where: { $0.id == groupID }) else {
            throw SessionGroupError.unknownGroup(groupID)
        }
        state.groups[index].name = name
        return state.groups[index]
    }

    /// Delete a group. Its sessions are ungrouped, as if the operator had moved
    /// each one out, so no rule puts them back. Returns them.
    @discardableResult
    public static func delete(_ groupID: UUID, in state: inout SessionGroupState) throws -> [UUID] {
        guard state.group(groupID) != nil else { throw SessionGroupError.unknownGroup(groupID) }
        state.groups.removeAll { $0.id == groupID }
        let members = state.members.compactMap { $0.value.groupID == groupID ? $0.key : nil }
        for id in members { state.members[id] = SessionGroupMembership(groupID: nil, placedBy: .manual) }
        return members.sorted { $0.uuidString < $1.uuidString }
    }

    /// Put sessions in a group, moving any that are in another: a session is
    /// in at most one. All or nothing: an unknown group or session, or a
    /// Manager, refuses the whole change.
    public static func add(
        _ sessionIDs: [UUID], to groupID: UUID, sessions: [SessionGroupCandidate], in state: inout SessionGroupState
    ) throws {
        guard state.group(groupID) != nil else { throw SessionGroupError.unknownGroup(groupID) }
        let ids = try checked(sessionIDs, sessions: sessions)
        for id in ids { state.members[id] = SessionGroupMembership(groupID: groupID, placedBy: .manual) }
    }

    /// Take sessions out of their groups. Each stays out: no rule places it
    /// again. A session in no group is kept out of the rules the same way.
    /// Returns the ones that were in a group.
    @discardableResult
    public static func remove(
        _ sessionIDs: [UUID], sessions: [SessionGroupCandidate], in state: inout SessionGroupState
    ) throws -> [UUID] {
        let ids = try checked(sessionIDs, sessions: sessions)
        var removed: [UUID] = []
        for id in ids {
            if state.groupID(for: id) != nil { removed.append(id) }
            state.members[id] = SessionGroupMembership(groupID: nil, placedBy: .manual)
        }
        return removed
    }

    /// `ids` without repeats, once each names a session that isn't a Manager.
    private static func checked(_ ids: [UUID], sessions: [SessionGroupCandidate]) throws -> [UUID] {
        guard !ids.isEmpty else { throw SessionGroupError.noSessions }
        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<UUID> = []
        var out: [UUID] = []
        for id in ids where seen.insert(id).inserted {
            guard let session = byID[id] else { throw SessionGroupError.unknownSession(id) }
            if session.kind == .manager { throw SessionGroupError.manager(id) }
            out.append(id)
        }
        return out
    }
}
